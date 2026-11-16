import 'dart:convert';
import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

import 'package:archive/archive_io.dart' show InputFileStream, ZipDirectory, ZipFile, getCrc32;

/// Runs off the UI isolate. Only the central directory and bounded entry
/// buffers are held in memory, including for ZIP64 archives.
bool validateArchiveZip(String path) {
  InputFileStream? input;
  try {
    input = InputFileStream(path);
    final length = input.length;
    if (length < 22 || input.readUint32() != ZipFile.zipFileSignature) {
      return false;
    }
    // Bound the end-record lookup; the library otherwise scans an entire
    // corrupt multi-GB file if the end record is missing.
    final tailLength = length.clamp(22, 22 + 65535);
    final tail = ByteData.sublistView(input.subset(length - tailLength, tailLength).toUint8List());
    var end = tailLength - 22;
    while (end >= 0 && tail.getUint32(end, Endian.little) != ZipDirectory.eocdLocatorSignature) {
      end--;
    }
    if (end < 0 || end + 22 + tail.getUint16(end + 20, Endian.little) != tailLength) {
      return false;
    }
    var centralSize = tail.getUint32(end + 12, Endian.little);
    final centralOffset = tail.getUint32(end + 16, Endian.little);
    final endPosition = length - tailLength + end;
    if (centralSize == 0xffffffff ||
        centralOffset == 0xffffffff ||
        tail.getUint16(end + 8, Endian.little) == 0xffff ||
        tail.getUint16(end + 4, Endian.little) == 0xffff) {
      if (endPosition < 20) {
        return false;
      }
      final locator = ByteData.sublistView(input.subset(endPosition - 20, 20).toUint8List());
      final offset = locator.getUint64(8, Endian.little);
      if (locator.getUint32(0, Endian.little) != ZipDirectory.zip64EocdLocatorSignature || offset < 4 || offset > endPosition - 20 - 56) {
        return false;
      }
      final zip64 = ByteData.sublistView(input.subset(offset, 56).toUint8List());
      if (zip64.getUint32(0, Endian.little) != ZipDirectory.zip64EocdSignature) {
        return false;
      }
      centralSize = zip64.getUint64(40, Endian.little);
      if (zip64.getUint64(48, Endian.little) > offset - centralSize) {
        return false;
      }
    } else if (centralOffset > endPosition - centralSize) {
      return false;
    }
    if (centralSize <= 0 || centralSize > 64 * 1024 * 1024) {
      return false;
    }
    input.position = 0;
    final directory = ZipDirectory.read(input);
    if (directory.numberOfThisDisk != 0 ||
        directory.diskWithTheStartOfTheCentralDirectory != 0 ||
        directory.filePosition != endPosition ||
        directory.centralDirectorySize != centralSize ||
        directory.centralDirectoryOffset < 4 ||
        directory.centralDirectoryOffset + directory.centralDirectorySize > directory.filePosition ||
        directory.fileHeaders.isEmpty ||
        directory.totalCentralDirectoryEntries != directory.fileHeaders.length) {
      return false;
    }
    var files = 0;
    for (final header in directory.fileHeaders) {
      final file = header.file;
      final raw = file?.rawContent;
      final name = header.filename.replaceAll('\\', '/');
      if (file == null ||
          raw == null ||
          raw.length != header.compressedSize ||
          header.diskNumberStart != 0 ||
          header.localHeaderOffset! >= directory.centralDirectoryOffset ||
          (header.externalFileAttributes! >> 16 & 0xf000) == 0xa000 ||
          (file.flags & 1) != 0 ||
          file.compressionMethod != header.compressionMethod ||
          name.isEmpty ||
          name.startsWith('/') ||
          name.contains(':') ||
          name.contains('\u0000') ||
          name.split('/').contains('..')) {
        return false;
      }
      final sink = _ZipCrcSink(header.uncompressedSize!);
      final Sink<List<int>> decoder;
      if (header.compressionMethod == 0) {
        decoder = sink;
      } else if (header.compressionMethod == 8) {
        decoder = ZLibDecoder(raw: true).startChunkedConversion(sink);
      } else {
        return false;
      }
      try {
        while (!raw.isEOS) {
          final bytes = raw.readBytes(64 * 1024).toUint8List();
          if (bytes.isEmpty) {
            return false;
          }
          decoder.add(bytes);
        }
      } finally {
        decoder.close();
      }
      if (sink.length != header.uncompressedSize || sink.crc != header.crc32) {
        return false;
      }
      if (!name.endsWith('/')) {
        files++;
      }
    }
    return files > 0;
  } catch (_) {
    // Invalid input can throw either an archive/IO exception or a range error.
    return false;
  } finally {
    input?.closeSync();
  }
}

class _ZipCrcSink extends ByteConversionSinkBase {
  _ZipCrcSink(this.expectedLength);

  final int expectedLength;
  int length = 0;
  int crc = 0;

  @override
  void add(List<int> chunk) {
    length += chunk.length;
    if (length > expectedLength) {
      throw const FormatException('ZIP entry exceeds its declared size.');
    }
    crc = getCrc32(chunk, crc);
  }

  @override
  void close() {}
}
