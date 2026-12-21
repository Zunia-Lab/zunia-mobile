import 'package:flutter_test/flutter_test.dart';
import 'package:zunia_mobile/widgets/activity_row.dart';

void main() {
  test('shortens an address in a history subtitle', () {
    expect(
      shortSubtitle('to osmo1qyqszqgpqyqszqgpqyqszqgpqyqszqgpk3m9x2'),
      'to osmo1qyqsz…k3m9x2',
    );
  });

  test('shortens an address whose prefix has an underscore, and keeps what comes after it', () {
    expect(
      shortSubtitle('on addr_safro1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpk3m9x2 · 2h ago'),
      'on addr_safro1qyqs…k3m9x2 · 2h ago',
    );
  });

  test('leaves short words and hashes alone', () {
    expect(shortSubtitle('via Skip Go'), 'via Skip Go');
    expect(shortSubtitle('pool #1464'), 'pool #1464');
  });
}
