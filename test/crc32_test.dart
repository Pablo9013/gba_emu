import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/crc32.dart';

void main() {
  test('matches the standard CRC32 check value', () {
    expect(crc32('123456789'.codeUnits), 0xCBF43926);
  });

  test('empty input is 0', () {
    expect(crc32(const []), 0);
  });

  test('only the low byte of each value is used', () {
    expect(crc32([0x100 | 0x41]), crc32([0x41])); // 'A'
  });

  test('result stays within 32 bits', () {
    final c = crc32(List<int>.filled(16384, 0xFF));
    expect(c, inInclusiveRange(0, 0xFFFFFFFF));
  });
}
