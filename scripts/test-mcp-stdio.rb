#!/usr/bin/env ruby
# Live-pipe regression: stdin deliberately remains open while awaiting each reply.
require 'json'
require 'open3'
require 'timeout'

binary = ARGV.fetch(0, File.expand_path('../.build/debug/SnapinMCP', __dir__))
Open3.popen3(binary) do |input, output, errors, child|
  begin
    request = lambda do |body|
      input.write(JSON.generate(body) + "\n")
      input.flush
      Timeout.timeout(3) { JSON.parse(output.readline) }
    end
    initialized = request.call(jsonrpc: '2.0', id: 1, method: 'initialize', params: {})
    raise 'initialize failed' unless initialized.dig('result', 'serverInfo', 'name') == 'snapin-mcp'
    input.write("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n")
    tools = request.call(jsonrpc: '2.0', id: 2, method: 'tools/list')
    names = tools.fetch('result').fetch('tools').map { |tool| tool.fetch('name') }.sort
    raise "wrong tool catalog: #{names}" unless names == %w[capture deliver_capture edit_capture find_text get_last_capture list_capture_targets process_capture screen_status]
    raise 'wrong helper version' unless initialized.dig('result', 'serverInfo', 'version') == '1.2.0'
    catalog = tools.fetch('result').fetch('tools').to_h { |tool| [tool.fetch('name'), tool] }
    edit = catalog.fetch('edit_capture').fetch('inputSchema').fetch('properties')
    delivery = catalog.fetch('deliver_capture').fetch('inputSchema').fetch('properties')
    raise 'missing text annotation' unless edit.fetch('action').fetch('enum').include?('annotate_text') && edit.key?('text_target')
    raise 'missing task attachment' unless delivery.fetch('action').fetch('enum').include?('attachment') && delivery.key?('filename')
    raise 'capture missing text wait' unless catalog.dig('capture', 'inputSchema', 'properties', 'wait_for_text')
    kinds = catalog.dig('edit_capture', 'inputSchema', 'properties', 'operations', 'items', 'oneOf', 0, 'properties', 'annotation', 'properties', 'kind', 'enum')
    raise 'missing annotation kinds' unless %w[number spotlight].all? { |kind| kinds.include?(kind) }
    invalid = request.call(jsonrpc: '2.0', id: 20, method: 'tools/call', params: { name: 'deliver_capture', arguments: { capture_id: 'a', action: 'export', path: '/tmp/not-allowed' } })
    raise 'export accepted arbitrary path' unless invalid.dig('result', 'isError') == true
    invalid = request.call(jsonrpc: '2.0', id: 21, method: 'tools/call', params: { name: 'process_capture', arguments: { action: 'crop', capture_ids: ['a'] } })
    raise 'crop accepted missing rect' unless invalid.dig('result', 'isError') == true
    # Multiple buffered lines and split input must both preserve framing.
    input.write('{"jsonrpc":"2.0","id":3,')
    input.flush
    input.write('"method":"ping"}' + "\n" + '{"jsonrpc":"2.0","id":4,"method":"ping"}' + "\n")
    input.flush
    replies = Timeout.timeout(3) { [JSON.parse(output.readline), JSON.parse(output.readline)] }
    raise 'framing failed' unless replies.map { |reply| reply['id'] } == [3, 4]
    input.write('x' * (64 * 1_024 + 1) + "\n")
    input.flush
    rejected = Timeout.timeout(3) { JSON.parse(output.readline) }
    raise 'oversized request was not rejected' unless rejected.dig('error', 'code') == -32700
    recovered = request.call(jsonrpc: '2.0', id: 5, method: 'ping')
    raise 'reader did not recover after oversized frame' unless recovered['id'] == 5
    input.close
    raise 'helper did not exit cleanly' unless Timeout.timeout(3) { child.value.success? }
    raise 'unexpected stderr output' unless errors.read.empty?
    puts 'PASS: live-pipe initialize, eight tools, workflow schemas/validation, notification, split/batched frames, oversized recovery, EOF'
  ensure
    Process.kill('TERM', child.pid) if child.alive?
  end
end
