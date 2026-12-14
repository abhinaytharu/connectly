import 'package:connectly_android/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows mode switch and start button', (tester) async {
    await tester.pumpWidget(const ConnectlyApp());

    expect(find.text('Receive'), findsOneWidget);
    expect(find.text('Send'), findsOneWidget);
    expect(find.text('Start receiving'), findsOneWidget);
  });
}
