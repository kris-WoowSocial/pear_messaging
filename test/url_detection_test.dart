import 'package:flutter_test/flutter_test.dart';
import 'package:pear_messaging/core/services/url_preview_service.dart';

List<String> urls(String text) => UrlPreviewService.findUrls(text);

void main() {
  group('emails are not websites', () {
    for (final text in [
      'kris@speedr.co',
      'mail me at kris@speedr.co.',
      'kris.smith@speedr.co',
      '(kris+test@mail.speedr.co)',
      'mailto:kris@speedr.co',
      'KRIS@SPEEDR.CO',
    ]) {
      test(text, () => expect(urls(text), isEmpty));
    }
  });

  group('real links still detected', () {
    test('bare domain', () => expect(urls('see speedr.co'), ['https://speedr.co']));
    test('https', () => expect(urls('https://vant.chat/x'), ['https://vant.chat/x']));
    test('www', () => expect(urls('www.google.com'), ['https://www.google.com']));
    test('@ in path (medium)',
        () => expect(urls('medium.com/@kris'), ['https://medium.com/']));
    test('email and link in same message', () {
      expect(urls('email kris@speedr.co or visit speedr.co/about'),
          ['https://speedr.co/about']);
    });
  });
}
