#!/usr/bin/env ruby
require 'minitest/autorun'
require_relative 'app-archive'

class AppArchiveTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir(['snapin-archive-test-', '.noindex'], '/private/tmp')
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def source_app
    app = File.join(@root, 'Snapin.app')
    FileUtils.mkdir_p(File.join(app, 'Contents/MacOS'))
    File.binwrite(File.join(app, 'Contents/Info.plist'), '<plist>synthetic fixture</plist>')
    File.binwrite(File.join(app, 'Contents/MacOS/ScreenPin'), "synthetic executable\0" * 100)
    File.chmod(0o755, File.join(app, 'Contents/MacOS/ScreenPin'))
    app
  end

  # A minimal stored ZIP writer makes malformed inputs deterministic. It never
  # asks an extractor to create the hostile paths/symlinks used by these tests.
  def archive(entries, corrupt_crc: false, extra: ''.b, deflate: false, declared_size: nil)
    body = ''.b; directory = ''.b
    entries.each do |name, content, kind|
      name = name.b; content = content.b
      crc = Zlib.crc32(content) ^ (corrupt_crc ? 1 : 0)
      packed = content
      if deflate
        compressor = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -Zlib::MAX_WBITS)
        packed = compressor.deflate(content, Zlib::FINISH); compressor.close
      end
      size = declared_size || content.bytesize
      method = deflate ? 8 : 0
      offset = body.bytesize
      body << [0x04034b50, 20, 0, method, 0, 0, crc, packed.bytesize, size,
        name.bytesize, extra.bytesize].pack('VvvvvvVVVvv') << name << extra << packed
      directory << [0x02014b50, 0x0314, 20, 0, method, 0, 0, crc, packed.bytesize,
        size, name.bytesize, extra.bytesize, 0, 0, 0, (kind || 0o100644) << 16, offset]
        .pack('VvvvvvvVVVvvvvvVV') << name << extra
    end
    ending = [0x06054b50, 0, 0, entries.length, entries.length, directory.bytesize,
      body.bytesize, 0].pack('VvvvvVVv')
    path = File.join(@root, 'test.zip')
    File.binwrite(path, body + directory + ending)
    path
  end

  def required
    [['Snapin.app/Contents/Info.plist', 'plist', nil],
      ['Snapin.app/Contents/MacOS/ScreenPin', 'binary', 0o100755]]
  end

  def test_round_trip_preserves_every_byte_and_executable_mode
    app = source_app
    zip = File.join(@root, 'Snapin.app.zip')
    AppArchive.create(app, zip)
    destination = File.join(@root, 'unpack'); Dir.mkdir(destination)
    extracted = AppArchive.extract(zip, destination)
    assert_equal File.join(destination, 'Snapin.app'), extracted
    %w[Info.plist MacOS/ScreenPin].each do |relative|
      assert_equal File.binread(File.join(app, 'Contents', relative)),
        File.binread(File.join(extracted, 'Contents', relative))
    end
    assert_equal 0o755, File.stat(File.join(extracted, 'Contents/MacOS/ScreenPin')).mode & 0o777
    assert_equal 0o600, File.stat(zip).mode & 0o777
  end

  def test_refuses_symlink_source_and_does_not_overwrite_existing_archive
    app = source_app
    File.symlink('/Applications', File.join(app, 'Contents/linked'))
    zip = File.join(@root, 'Snapin.app.zip')
    assert_raises(AppArchive::Invalid) { AppArchive.create(app, zip) }
    refute File.exist?(zip)
    File.binwrite(zip, 'keep this')
    assert_raises(AppArchive::Invalid) { AppArchive.create(app, zip) }
    assert_equal 'keep this', File.binread(zip)
  end

  def test_rejects_traversal_absolute_paths_and_extra_roots_before_extraction
    ['Snapin.app/Contents/../../outside', '/tmp/outside', 'Other.app/Contents/payload',
      'Snapin.app/Contents/./alias', 'Snapin.app/Contents\\..\\outside'].each do |name|
      destination = File.join(@root, 'out'); Dir.mkdir(destination)
      assert_raises(AppArchive::Invalid) { AppArchive.extract(archive(required + [[name, 'bad', nil]]), destination) }
      assert_equal [], Dir.children(destination)
      Dir.rmdir(destination)
    end
  end

  def test_rejects_symlink_archive_and_case_collisions
    assert_raises(AppArchive::Invalid) do
      AppArchive.validate(archive(required + [['Snapin.app/Contents/link', '/Applications', 0o120777]]))
    end
    assert_raises(AppArchive::Invalid) do
      AppArchive.validate(archive(required + [['Snapin.app/Contents/INFO.plist', 'alias', nil]]))
    end
  end

  def test_rejects_corrupt_crc_truncation_and_unsupported_alternate_paths
    assert_raises(AppArchive::Invalid) { AppArchive.validate(archive(required, corrupt_crc: true)) }
    path = archive(required); File.truncate(path, File.size(path) - 3)
    assert_raises(AppArchive::Invalid) { AppArchive.validate(path) }
    assert_raises(AppArchive::Invalid) do
      AppArchive.validate(archive(required, extra: [0x7075, 3].pack('vv') + 'bad'))
    end
  end

  def test_rejects_declared_size_and_entry_count_limits
    path = archive(required)
    bytes = File.binread(path); central = bytes.index("PK\x01\x02".b)
    bytes[central + 24, 4] = [AppArchive::MAX_FILE_BYTES + 1].pack('V')
    File.binwrite(path, bytes)
    assert_raises(AppArchive::Invalid) { AppArchive.validate(path) }
    entries = required + (AppArchive::MAX_ENTRIES.times.map { |i| ["Snapin.app/Contents/item#{i}", '', nil] })
    assert_raises(AppArchive::Invalid) { AppArchive.validate(archive(entries)) }
  end

  def test_rejects_local_header_path_mismatch_and_nonempty_destination
    path = archive(required)
    bytes = File.binread(path); bytes[30] = 'X'; File.binwrite(path, bytes)
    assert_raises(AppArchive::Invalid) { AppArchive.validate(path) }
    destination = File.join(@root, 'out'); Dir.mkdir(destination)
    File.write(File.join(destination, 'keep'), 'existing')
    assert_raises(AppArchive::Invalid) { AppArchive.extract(archive(required), destination) }
    assert_equal 'existing', File.read(File.join(destination, 'keep'))
  end

  def test_streamed_inflate_rejects_actual_expansion_beyond_declared_size_before_writing
    path = archive([['Snapin.app/Contents/Info.plist', '0' * 131_072, nil]],
      deflate: true, declared_size: 1)
    destination = File.join(@root, 'out'); Dir.mkdir(destination)
    error = assert_raises(AppArchive::Invalid) { AppArchive.extract(path, destination) }
    assert_includes error.message, 'exceeds declared size'
    assert_empty Dir.children(destination)
  end

  def test_rejects_path_override_independently_in_local_and_central_extra
    [false, true].each do |local|
      path = archive(required, extra: [0x5855, 3].pack('vv') + 'bad')
      bytes = File.binread(path)
      extra_offset = if local
        30 + AppArchive.u16(bytes, 26)
      else
        central = bytes.index("PK\x01\x02".b)
        central + 46 + AppArchive.u16(bytes, central + 28)
      end
      bytes[extra_offset, 2] = [0x7075].pack('v'); File.binwrite(path, bytes)
      assert_raises(AppArchive::Invalid) { AppArchive.validate(path) }
    end
  end

  def test_replacing_external_input_after_validation_cannot_change_extracted_bytes
    app = source_app
    zip = File.join(@root, 'Snapin.app.zip'); AppArchive.create(app, zip)
    destination = File.join(@root, 'unpack'); Dir.mkdir(destination)
    validate = AppArchive.method(:validate)
    checked = false
    wrapped = lambda do |path|
      refute_equal zip, path
      assert_equal 0o600, File.stat(path).mode & 0o777
      assert_equal 0o700, File.stat(File.dirname(path)).mode & 0o777
      result = validate.call(path)
      File.binwrite(zip, 'external archive replaced after validation')
      checked = true
      result
    end
    extracted = AppArchive.stub(:validate, wrapped) { AppArchive.extract(zip, destination) }
    assert checked
    assert_equal File.binread(File.join(app, 'Contents/MacOS/ScreenPin')),
      File.binread(File.join(extracted, 'Contents/MacOS/ScreenPin'))
    assert_equal ['Snapin.app'], Dir.children(destination)
  end
end
