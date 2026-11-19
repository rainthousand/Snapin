#!/usr/bin/env ruby
require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'shellwords'

class PackagingHdiutilTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir(['snapin-dmg-shim-', '.noindex'], '/private/tmp')
    @mount = File.join(@root, 'Volumes/dmg.fixture')
    FileUtils.mkdir_p(File.join(@mount, 'Snapin.app/Contents'))
    File.write(File.join(@mount, 'Snapin.app/Contents/Info.plist'), 'local.screenpin.app')
    @ls_log = File.join(@root, 'registered-paths')
    @disk_log = File.join(@root, 'disk-calls')
    @input = File.join(@root, 'attach-input')
    File.write(@input, "/dev/disk99\tGUID_partition_scheme\n/dev/disk99s2\tApple_HFS\t#{@mount}\n")
    fake_hdi = executable('real-hdiutil', <<~SH)
      printf '%s\n' "$*" >> #{Shellwords.escape(@disk_log)}
      if [ "$1" = attach ]; then /bin/cat #{Shellwords.escape(@input)}; fi
      exit "${TEST_HDI_RESULT:-0}"
    SH
    fake_ls = executable('lsregister', <<~SH)
      printf '%s\n' "$*" >> #{Shellwords.escape(@ls_log)}
      exit 43
    SH
    fake_plist = executable('plistbuddy', '/bin/cat "$3"')
    source = File.read(File.join(__dir__, 'packaging-hdiutil.sh'))
      .gsub('/usr/bin/hdiutil', Shellwords.escape(fake_hdi))
      .gsub('/usr/libexec/PlistBuddy', Shellwords.escape(fake_plist))
      .gsub('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', fake_ls)
      .gsub('/Volumes/dmg\\.', "#{Regexp.escape(File.join(@root, 'Volumes'))}/dmg\\.")
    @shim = File.join(@root, 'hdiutil'); File.write(@shim, source)
    @env = { 'SNAPIN_DMG_TRACE_DIR' => @root }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def executable(name, body)
    path = File.join(@root, name)
    File.write(path, "#!/bin/bash\n#{body}\n"); File.chmod(0o700, path)
    path
  end

  def invoke(*args, result: 0)
    Open3.capture3(@env.merge('TEST_HDI_RESULT' => result.to_s), '/bin/bash', @shim, *args)
  end

  def attach
    output, error, status = invoke('attach', 'synthetic.dmg', '-nobrowse')
    assert status.success?, error
    assert_equal File.read(@input), output
  end

  def test_unregisters_only_this_mounted_app_before_matching_detach_and_ignores_cleanup_failure
    attach
    _output, error, status = invoke('detach', '/dev/disk99')
    assert status.success?, error
    assert_equal "-u #{@mount}/Snapin.app\n", File.read(@ls_log)
    assert_includes File.read(@disk_log), "detach /dev/disk99\n"
  end

  def test_other_device_is_never_unregistered
    attach
    assert invoke('detach', '/dev/disk9').last.success?
    refute File.exist?(@ls_log)
  end

  def test_other_bundle_is_never_unregistered
    attach
    File.write(File.join(@mount, 'Snapin.app/Contents/Info.plist'), 'some.other.app')
    assert invoke('detach', '/dev/disk99').last.success?
    refute File.exist?(@ls_log)
  end

  def test_without_this_process_attach_no_unregistration_occurs
    assert invoke('detach', '/dev/disk99').last.success?
    refute File.exist?(@ls_log)
  end

  def test_preserves_real_hdiutil_failure_and_arguments
    output, _error, status = invoke('info', '-plist', result: 7)
    assert_equal '', output
    assert_equal 7, status.exitstatus
    assert_equal "info -plist\n", File.read(@disk_log)
    refute File.exist?(@ls_log)
  end
end
