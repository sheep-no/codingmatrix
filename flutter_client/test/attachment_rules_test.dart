import 'package:codingmatrix_desktop/infrastructure/chat/attachment_rules.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('允许列表内的文件通过本地预校验', () {
    expect(validateAttachment(name: 'a.txt', size: 10), isNull);
    expect(validateAttachment(name: 'photo.PNG', size: 10), isNull);
    expect(validateAttachment(name: 'archive.tar', size: 10), isNull);
    expect(validateAttachment(name: 'slides.pptx', size: 10), isNull);
    expect(
      validateAttachment(name: 'at_limit.zip', size: attachmentMaxBytes),
      isNull,
    );
  });

  test('扩展名不在白名单时给出明确类型错误', () {
    expect(validateAttachment(name: 'big.bin', size: 10), contains('.bin'));
    expect(validateAttachment(name: 'app.apk', size: 10), contains('.apk'));
    expect(validateAttachment(name: 'noext', size: 10), contains('不支持'));
  });

  test('超过大小上限时给出上限说明', () {
    final reason = validateAttachment(
      name: 'big.zip',
      size: attachmentMaxBytes + 1,
    );
    expect(reason, contains(attachmentMaxSizeLabel()));
  });

  test('空文件被拒绝', () {
    expect(validateAttachment(name: 'a.txt', size: 0), '文件不能为空');
  });
}
