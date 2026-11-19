#!/usr/bin/env ruby
# Build/local-install helper only. Never included in the application or DMG.
# Validate paths, file kinds, real inflated sizes and CRCs before ditto can write.
require 'fileutils'
require 'tmpdir'
require 'zlib'

module AppArchive
  class Invalid < StandardError; end
  MAX_BYTES = 256 * 1024 * 1024
  MAX_FILE_BYTES = 64 * 1024 * 1024
  MAX_ENTRIES = 1024
  ROOTS = ['Snapin.app', 'ScreenPin.app'].freeze

  def self.fail!(message)
    raise Invalid, message
  end

  def self.u16(bytes, offset)
    bytes.byteslice(offset, 2).unpack1('v')
  end

  def self.u32(bytes, offset)
    bytes.byteslice(offset, 4).unpack1('V')
  end

  def self.safe_extras!(bytes, offset, length)
    ending = offset + length
    while offset < ending
      fail!('Truncated ZIP extra field') unless offset + 4 <= ending
      tag = u16(bytes, offset); size = u16(bytes, offset + 2)
      # Timestamps / Unix IDs only. Unicode alternate paths, Zip64 and Apple
      # metadata path indirections must never override the names checked below.
      fail!('Unsupported ZIP extra field') unless [0x5455, 0x5855, 0x7855, 0x7875].include?(tag) && offset + 4 + size <= ending
      offset += 4 + size
    end
  end

  def self.bounded_bytes(path)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |input|
      input.binmode
      stat = input.stat
      fail!('Archive must be a bounded regular file') unless stat.file? && stat.size <= MAX_BYTES
      bytes = input.read(MAX_BYTES + 1) || ''.b
      fail!('Archive grew beyond limit') if bytes.bytesize > MAX_BYTES
      bytes
    end
  end

  def self.validate(path)
    bytes = bounded_bytes(path)
    ending = bytes.rindex("PK\x05\x06".b)
    fail!('Missing ZIP directory') unless ending && ending >= bytes.bytesize - 65_557 && ending + 22 <= bytes.bytesize
    fail!('Unsupported split or trailing ZIP data') unless u16(bytes, ending + 4).zero? &&
      u16(bytes, ending + 6).zero? && u16(bytes, ending + 8) == u16(bytes, ending + 10) &&
      ending + 22 + u16(bytes, ending + 20) == bytes.bytesize
    count = u16(bytes, ending + 10)
    offset = u32(bytes, ending + 16)
    fail!('Unsafe ZIP directory size') unless count.between?(1, MAX_ENTRIES) &&
      offset + u32(bytes, ending + 12) == ending
    names = {}; entries = []; root = nil; total = 0; ranges = []
    count.times do
      fail!('Invalid ZIP entry') unless offset + 46 <= ending && bytes.byteslice(offset, 4) == "PK\x01\x02".b
      flags = u16(bytes, offset + 8); method = u16(bytes, offset + 10)
      crc = u32(bytes, offset + 16); packed = u32(bytes, offset + 20); size = u32(bytes, offset + 24)
      name_size = u16(bytes, offset + 28); extra_size = u16(bytes, offset + 30)
      record_end = offset + 46 + name_size + extra_size + u16(bytes, offset + 32)
      fail!('Unsupported ZIP entry') unless record_end <= ending && (flags & ~0x080e).zero? &&
        [0, 8].include?(method) && u16(bytes, offset + 34).zero? && size <= MAX_FILE_BYTES
      name = bytes.byteslice(offset + 46, name_size)
      safe_extras!(bytes, offset + 46 + name_size, extra_size)
      # Product payload names are ASCII; rejecting ambiguous Unicode/case aliases
      # also prevents collisions on the default case-insensitive APFS volume.
      fail!('Unsafe archive path') unless name.ascii_only? && !name.match?(/[\\:\x00-\x1f\x7f]/) &&
        !name.start_with?('/') && name.bytesize.between?(1, 1024)
      parts = name.delete_suffix('/').split('/', -1)
      fail!('Unsafe archive path') unless parts.length <= 16 && ROOTS.include?(parts.first) &&
        parts.none? { |part| part.empty? || part == '.' || part == '..' } &&
        (parts.length == 1 || parts[1] == 'Contents')
      root ||= parts.first
      fail!('Multiple applications or colliding paths') unless root == parts.first && !names.key?(name.delete_suffix('/').downcase)
      names[name.delete_suffix('/').downcase] = true
      directory = name.end_with?('/')
      kind = (u32(bytes, offset + 38) >> 16) & 0o170000
      fail!('Archive contains a link or special file') unless [0, directory ? 0o040000 : 0o100000].include?(kind)
      fail!('Nonempty archive directory') if directory && (!size.zero? || !packed.zero?)
      total += size
      fail!('Archive expands beyond limit') if total > MAX_BYTES
      local = u32(bytes, offset + 42)
      fail!('Invalid local ZIP entry') unless local + 30 <= offset && bytes.byteslice(local, 4) == "PK\x03\x04".b &&
        u16(bytes, local + 6) == flags && u16(bytes, local + 8) == method && u16(bytes, local + 26) == name_size
      fail!('Mismatched local ZIP path') unless bytes.byteslice(local + 30, name_size) == name
      safe_extras!(bytes, local + 30 + name_size, u16(bytes, local + 28))
      data_at = local + 30 + name_size + u16(bytes, local + 28)
      fail!('ZIP payload is out of bounds') unless data_at + packed <= u32(bytes, ending + 16)
      ranges << [local, data_at + packed]
      actual = 0; actual_crc = 0
      consume = lambda do |chunk|
        actual += chunk.bytesize
        fail!('Inflated ZIP entry exceeds declared size') if actual > size
        actual_crc = Zlib.crc32(chunk, actual_crc)
      end
      if method.zero?
        fail!('Invalid stored ZIP entry size') unless packed == size
        consume.call(bytes.byteslice(data_at, packed))
      else
        inflater = Zlib::Inflate.new(-Zlib::MAX_WBITS)
        begin
          cursor = 0
          while cursor < packed
            chunk = bytes.byteslice(data_at + cursor, [16_384, packed - cursor].min)
            inflater.inflate(chunk) { |inflated| consume.call(inflated) }
            cursor += chunk.bytesize
          end
          fail!('Incomplete or trailing deflate data') unless inflater.finished? && inflater.total_in == packed
        ensure
          inflater.close
        end
      end
      fail!('ZIP size or CRC mismatch') unless actual == size && actual_crc == crc
      entries << [name.delete_suffix('/'), directory, size]
      offset = record_end
    end
    fail!('ZIP directory count mismatch') unless offset == ending
    ranges.sort.each_cons(2) { |left, right| fail!('Overlapping ZIP entries') if left[1] > right[0] }
    required = ["#{root}/Contents/Info.plist", "#{root}/Contents/MacOS/ScreenPin"]
    fail!('Missing application files') unless required.all? { |name| entries.any? { |entry| entry[0] == name && !entry[1] } }
    [root, entries]
  rescue Zlib::Error, NoMethodError, ArgumentError => error
    raise Invalid, "Invalid ZIP structure (#{error.class})"
  end

  def self.tree_is_regular!(root)
    fail!('Application must be a directory') unless File.lstat(root).directory?
    Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).each do |item|
      next if ['.', '..'].include?(File.basename(item))
      stat = File.lstat(item)
      fail!('Application contains a link or special file') unless stat.file? || stat.directory?
    end
  end

  def self.create(source, output)
    fail!('Expected Snapin.app or ScreenPin.app') unless ROOTS.include?(File.basename(source))
    fail!('Refusing to replace an existing archive') if File.exist?(output) || File.symlink?(output)
    tree_is_regular!(source)
    created = false
    begin
      created = true
      fail!('Archive creation failed') unless system('/usr/bin/ditto', '-c', '-k', '--keepParent', '--norsrc', '--noextattr', source, output)
      File.chmod(0o600, output)
      validate(output)
    rescue StandardError
      File.unlink(output) if created && File.file?(output) && !File.symlink?(output)
      raise
    end
  end

  def self.extract(source, destination)
    fail!('Extraction directory must be empty and real') unless File.lstat(destination).directory? && Dir.children(destination).empty?
    # The external path can be replaced after validation. Take one bounded read
    # from an open descriptor, then validate and extract the same private bytes.
    bytes = bounded_bytes(source)
    Dir.mktmpdir(['.snapin-zip-', '.noindex'], destination) do |temporary|
      snapshot = File.join(temporary, 'input.zip')
      File.open(snapshot, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(bytes) }
      root, entries = validate(snapshot)
      fail!('Archive extraction failed') unless system('/usr/bin/ditto', '-x', '-k', '--norsrc', '--noextattr', snapshot, destination)
      app = File.join(destination, root)
      tree_is_regular!(app)
      entries.each do |name, directory, size|
        stat = File.lstat(File.join(destination, name))
        fail!('Extracted ZIP structure mismatch') unless directory ? stat.directory? : stat.file? && stat.size == size
      end
      app
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    command, source, destination = ARGV
    AppArchive.fail!('Usage: app-archive.rb create|extract source destination') unless ARGV.length == 3
    case command
    when 'create' then AppArchive.create(source, destination)
    when 'extract' then puts AppArchive.extract(source, destination)
    else AppArchive.fail!('Unknown archive operation')
    end
  rescue StandardError => error
    warn "Application archive rejected: #{error.message}"
    exit 1
  end
end
