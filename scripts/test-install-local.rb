#!/usr/bin/env ruby
# Exercise the real replacement transaction in a private .noindex test root.
# No process, Launch Services, /Applications or user preference writes occur.
require 'minitest/autorun'
require 'open3'
require 'shellwords'
require_relative 'app-archive'

class LocalReplacementTest < Minitest::Test
  def setup
    skip 'Requires the existing signed local Snapin app as a read-only fixture' unless File.directory?('/Applications/Snapin.app')
    @root = Dir.mktmpdir(['snapin-install-test-', '.noindex'], '/private/tmp')
    @applications = File.join(@root, 'Applications'); Dir.mkdir(@applications)
    @installed = File.join(@applications, 'Snapin.app')
    @legacy = File.join(@applications, 'ScreenPin.app')
    FileUtils.cp_r('/Applications/Snapin.app', @installed)
    @repo = File.join(@root, 'repo'); FileUtils.mkdir_p(File.join(@repo, 'scripts'))
    project = File.expand_path('..', __dir__)
    FileUtils.cp(File.join(__dir__, 'app-archive.rb'), File.join(@repo, 'scripts/app-archive.rb'))
    verifier = <<~SH
      #!/bin/bash
      if [ "$1" = #{Shellwords.escape(@installed)} ] && [ -e #{Shellwords.escape(File.join(@root, 'fail-post-swap'))} ]; then exit 71; fi
      exec /bin/bash #{Shellwords.escape(File.join(project, 'scripts/verify-signing.sh'))} "$@"
    SH
    File.write(File.join(@repo, 'scripts/verify-signing.sh'), verifier)
    script = File.read(File.join(__dir__, 'install-local.sh'))
      .sub(/^root=.*$/, "root=#{Shellwords.escape(@repo)}")
      .sub('installed=/Applications/Snapin.app', "installed=#{Shellwords.escape(@installed)}")
      .sub('legacy=/Applications/ScreenPin.app', "legacy=#{Shellwords.escape(@legacy)}")
      .sub('/Applications/.snapin-update.XXXXXX', File.join(@applications, '.snapin-update.XXXXXX'))
      .sub(/^lsregister=.*$/, 'lsregister=/nonexistent-snapin-test-no-launch-services')
    @script = File.join(@repo, 'scripts/install-local.sh'); File.write(@script, script)
    fake_bin = File.join(@root, 'bin'); Dir.mkdir(fake_bin)
    File.write(File.join(fake_bin, 'pgrep'), "#!/bin/bash\nexit 1\n")
    File.chmod(0o755, File.join(fake_bin, 'pgrep'))
    @env = { 'PATH' => "#{fake_bin}:#{ENV.fetch('PATH')}", 'SCREENPIN_RESTART' => '0' }
    @source = File.join(@root, 'Snapin.app.zip')
    AppArchive.create('/Applications/Snapin.app', @source)
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  def run_install(source = @source)
    Open3.capture3(@env, '/bin/bash', @script, source)
  end

  def test_zip_replaces_one_canonical_app_and_preserves_archive_backups_and_live_helper_inode
    old_inode = File.stat(@installed).ino
    old_helper = File.stat(File.join(@installed, 'Contents/Helpers/snapin-mcp'))
    output, error, status = run_install
    assert status.success?, "#{output}\n#{error}"
    assert File.directory?(@installed)
    refute_equal old_inode, File.stat(@installed).ino
    backups = Dir.glob(File.join(@repo, 'dist', '**', 'Snapin.app.zip'))
    assert_equal 1, backups.length
    assert_equal 'Snapin.app', AppArchive.validate(backups.first).first
    assert_empty Dir.glob(File.join(@repo, 'dist', '**', '*.app'))
    assert_empty Dir.glob(File.join(@repo, 'dist', '**', '*.rollback'))
    assert_equal ['Snapin.app'], Dir.children(@applications)
    retained = Dir.glob(File.join(@repo, 'dist', '**', 'retained-helper', 'snapin-mcp'))
    assert_equal 1, retained.length
    assert_equal old_helper.dev, File.stat(retained.first).dev
    assert_equal old_helper.ino, File.stat(retained.first).ino
    assert File.executable?(retained.first)
    _result, signature_error, valid = Open3.capture3('/usr/bin/codesign', '--verify', '--strict', retained.first)
    assert valid.success?, signature_error
  end

  def test_failed_post_swap_verification_restores_original_bundle
    old_inode = File.stat(@installed).ino
    original = File.binread(File.join(@installed, 'Contents/_CodeSignature/CodeResources'))
    File.write(File.join(@root, 'fail-post-swap'), '')
    _output, error, status = run_install
    refute status.success?
    assert_includes error, 'previous app(s) restored'
    assert_equal old_inode, File.stat(@installed).ino
    assert_equal original, File.binread(File.join(@installed, 'Contents/_CodeSignature/CodeResources'))
    assert_equal 1, Dir.glob(File.join(@repo, 'dist', '**', 'Snapin.app.zip')).length
  end

  def test_invalid_archive_does_not_move_or_replace_existing_installation
    old_inode = File.stat(@installed).ino
    File.binwrite(@source, 'not a ZIP')
    _output, _error, status = run_install
    refute status.success?
    assert_equal old_inode, File.stat(@installed).ino
    assert_equal ['Snapin.app'], Dir.children(@applications)
    refute File.exist?(File.join(@repo, 'dist'))
  end

  def test_concurrent_destination_is_not_nested_or_overwritten_and_original_is_preserved
    old_inode = File.stat(@installed).ino
    script = File.read(@script).sub("rename_exact() {", <<~SH.chomp)
      rename_exact() {
        if [ "$1" = "$stage/Snapin.app" ] && [ "$2" = #{Shellwords.escape(@installed)} ]; then
          mkdir #{Shellwords.escape(@installed)}
          printf '%s' 'concurrent content' > #{Shellwords.escape(File.join(@installed, 'keep'))}
        fi
    SH
    File.write(@script, script)
    _output, error, status = run_install
    refute status.success?
    assert_includes error, 'destination changed concurrently'
    assert_equal 'concurrent content', File.read(File.join(@installed, 'keep'))
    refute File.exist?(File.join(@installed, 'Snapin.app'))
    originals = Dir.glob(File.join(@applications, '.snapin-update.*.noindex', 'Snapin.previous'))
    assert_equal 1, originals.length
    assert_equal old_inode, File.stat(originals.first).ino
  end
end
