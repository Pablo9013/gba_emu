// Standard (zlib / ISO-HDLC) CRC32, used to verify an imported GBA BIOS.
// Reversed polynomial 0xEDB88320, init/final XOR 0xFFFFFFFF.

int crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte & 0xFF;
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : (crc >> 1);
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
