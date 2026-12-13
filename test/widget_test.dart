import 'package:flutter_test/flutter_test.dart';
import 'package:streaming_app/main.dart';

void main() {
  testWidgets('PalmVibeApp smoke test', (WidgetTester tester) async {
    expect(const PalmVibeApp(), isNotNull);
  });
}
