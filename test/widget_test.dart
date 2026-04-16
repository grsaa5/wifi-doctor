import 'package:flutter_test/flutter_test.dart';
import 'package:wifi_doctor/main.dart';

void main() {
  testWidgets('App loads home screen', (WidgetTester tester) async {
    await tester.pumpWidget(const MyApp());
    await tester.pump();
    expect(find.text('WIFI DOCTOR'), findsOneWidget);
    expect(find.text('Check Connection'), findsOneWidget);
  });
}
