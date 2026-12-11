#!/bin/bash
# Build-machine, read-only release gate. No app launch, screen capture, TCC reset,
# mounting, signing, trust/keychain changes, preferences, or user data access.
set -euo pipefail
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [[ "$1" != /* ]] ||
   { [ "$#" -eq 2 ] && [[ "$2" != /* ]]; }; then
  echo 'Usage: bash scripts/check-release-compatibility.sh /absolute/Snapin.app [/absolute/Snapin.dmg]' >&2
  exit 2
fi
for tool in /usr/bin/ruby /usr/bin/otool /usr/bin/lipo /usr/bin/codesign /usr/bin/plutil; do
  [ -x "$tool" ] || { echo "Missing build-machine tool: $tool" >&2; exit 2; }
done
exec /usr/bin/ruby - "$@" <<'RUBY'
require 'json'
require 'find'
require 'open3'
require 'timeout'

def run(*command)
  output, errors, status = Open3.capture3(*command)
  raise "#{File.basename(command[0])} failed: #{errors.strip[0, 600]}" unless status.success?
  output
end
def inside?(path, root)
  path == root || path.start_with?(root + '/')
end
def system_path?(path)
  path.start_with?('/usr/lib/', '/System/Library/') || path == '/usr/lib' || path == '/System/Library'
end
def expand_loader(path, binary)
  File.expand_path(path.sub(/\A@(loader_path|executable_path)(?=\/|\z)/, File.dirname(binary)))
end

begin
  app = File.realpath(ARGV.fetch(0))
  raise 'Expected a Snapin.app bundle' unless File.basename(app) == 'Snapin.app' && File.directory?(app)
  info = JSON.parse(run('/usr/bin/plutil', '-convert', 'json', '-o', '-', app + '/Contents/Info.plist'))
  raise 'Unexpected bundle identity' unless info['CFBundleIdentifier'] == 'local.screenpin.app'
  raise 'Unexpected bundle executable' unless info['CFBundleExecutable'] == 'ScreenPin'
  raise 'Expected macOS 13.0 minimum in Info.plist' unless info['LSMinimumSystemVersion'] == '13.0'
  version = info.fetch('CFBundleShortVersionString')
  raise 'Missing release version/build' unless version.match?(/\A\d+\.\d+\.\d+\z/) && info.fetch('CFBundleVersion').match?(/\A\d+\z/)

  expected = %w[
    Contents/Info.plist
    Contents/Helpers/snapin-mcp
    Contents/MacOS/ScreenPin
    Contents/Resources/AppIcon.icns
    Contents/Resources/CodexSkill/SKILL.md
    Contents/Resources/CodexSkill/agents/openai.yaml
    Contents/Resources/CodexSkill/references/setup.md
    Contents/_CodeSignature/CodeResources
  ].sort
  actual = []
  Find.find(app) do |path|
    raise 'Unexpected symlink in app payload' if File.symlink?(path)
    actual << path.delete_prefix(app + '/') if File.file?(path)
  end
  raise "App payload differs from reviewed allowlist: #{((actual - expected) + (expected - actual)).sort.join(', ')}" unless actual.sort == expected
  puts 'PASS: exact app payload allowlist (no history, OCR text, logs, preferences or signing material)'

  binaries = [app + '/Contents/MacOS/ScreenPin', app + '/Contents/Helpers/snapin-mcp']
  binaries.each do |binary|
    raise "Builder home path in #{File.basename(binary)}" if File.binread(binary).include?((Dir.home + '/').b)
    run('/usr/bin/lipo', binary, '-verify_arch', 'arm64')
    load_commands = run('/usr/bin/otool', '-arch', 'arm64', '-l', binary)
    # LC_BUILD_VERSION is emitted for both Swift targets; do not accidentally
    # accept a binary whose newer deployment target was hidden by Info.plist.
    minos = load_commands.scan(/^\s*minos\s+(\d+(?:\.\d+){1,2})\s*$/).flatten
    raise 'Missing or incompatible arm64 deployment target' unless minos.length == 1 && minos[0].match?(/\A13\.0(?:\.0)?\z/)
    rpaths = []
    awaiting_path = false
    load_commands.each_line do |line|
      awaiting_path = true if line.strip == 'cmd LC_RPATH'
      if awaiting_path && (match = line.match(/^\s*path (.+) \(offset \d+\)/))
        rpaths << match[1]
        awaiting_path = false
      end
    end
    expanded = rpaths.map do |rpath|
      raise "Unsupported runtime search path: #{rpath}" unless rpath.start_with?('/', '@loader_path', '@executable_path')
      resolved = expand_loader(rpath, binary)
      raise "Development/external runtime search path: #{rpath}" unless system_path?(resolved) || inside?(resolved, app)
      resolved
    end
    dependencies = run('/usr/bin/otool', '-arch', 'arm64', '-L', binary).lines.drop(1).map do |line|
      line.strip.sub(/ \(compatibility version .*\z/, '')
    end
    dependencies.each do |dependency|
      candidates = if dependency.start_with?('@rpath/')
        expanded.map { |base| File.expand_path(dependency.delete_prefix('@rpath/'), base) }
      elsif dependency.start_with?('@loader_path/', '@executable_path/', '/')
        [expand_loader(dependency, binary)]
      else
        []
      end
      safe = candidates.any? { |path| system_path?(path) || (inside?(path, app) && File.file?(path)) }
      raise "Dependency is not system/bundled: #{dependency}" unless safe
    end
    run('/usr/bin/codesign', '--verify', '--strict', binary)
    puts "PASS: #{File.basename(binary)} arm64 / macOS 13.0 / system-or-bundled dependencies / strict signature"
  end
  run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
  puts 'PASS: bundle deep/strict signature (not a notarization or Gatekeeper approval)'

  # initialize is handled entirely by the helper, before broker/socket access.
  # Do not call screen_status, tools/call, capture or the GUI app from this gate.
  helper_version = nil
  Open3.popen3(binaries[1]) do |input, output, errors, child|
    begin
      input.write(JSON.generate(jsonrpc: '2.0', id: 1, method: 'initialize', params: {}) + "\n")
      input.flush
      response = Timeout.timeout(5) { output.gets(65_537) }
      raise 'Missing/oversized MCP initialize reply' unless response && response.bytesize <= 65_536
      result = JSON.parse(response)
      raise 'Invalid MCP initialize reply' unless result['id'] == 1 && result.dig('result', 'serverInfo', 'name') == 'snapin-mcp'
      helper_version = result.dig('result', 'serverInfo', 'version')
      input.close
      raise 'Helper did not exit after initialize/EOF' unless child.join(3) && child.value.success?
      raise 'Unexpected helper stderr' unless errors.read(8193).to_s.empty?
    ensure
      if child.alive?
        Process.kill('TERM', child.pid) rescue Errno::ESRCH
        unless child.join(1)
          Process.kill('KILL', child.pid) rescue Errno::ESRCH
          child.join
        end
      end
    end
  end
  raise "App/helper release mismatch: app #{version}, helper #{helper_version}" unless helper_version == version
  puts "PASS: app/helper version #{version}; initialize-only stdio probe (no screenshot/permission request)"
  if ARGV[1]
    raise 'Missing DMG file' unless File.file?(ARGV[1]) && ARGV[1].end_with?('.dmg')
    run('/usr/bin/hdiutil', 'verify', ARGV[1])
    puts 'PASS: DMG image integrity verified read-only; no mount or installation performed'
  end
  puts 'LIMIT: physical clean Mac, macOS 13 runtime APIs, mixed-scale dual displays, trackpad and Gatekeeper require separate acceptance.'
rescue StandardError => error
  warn "FAIL: #{error.message}"
  exit 1
end
RUBY
