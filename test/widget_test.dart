// Basic smoke test to ensure app boots.

import 'package:farmer_viewer/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('app renders title', (WidgetTester tester) async {
    await tester.pumpWidget(const FarmerViewerApp());
    expect(find.text('Farmer Master Viewer'), findsOneWidget);
  });
}
