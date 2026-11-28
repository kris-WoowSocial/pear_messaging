import 'package:flutter_test/flutter_test.dart';
import 'package:pear_messaging/core/services/pinned_http_client.dart';

void main() {
  test('pinned trust store loads into a SecurityContext without throwing', () {
    final client = PinnedHttpClient.newClient();
    client.close();
  });
}
