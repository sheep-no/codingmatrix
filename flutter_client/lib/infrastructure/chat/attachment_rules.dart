/// Client-side attachment limits.
///
/// These mirror the backend whitelist in `app/api/v1/file_upload.py` and
/// `app/core/config.py` so the picker rejects a file the server would refuse
/// instead of transferring it first and failing with a network-looking error.
const attachmentMaxBytes = 100 * 1024 * 1024;

const attachmentAllowedExtensions = <String>[
  // code
  'py', 'js', 'ts', 'java', 'cpp', 'c', 'go', 'rs', 'rb', 'html', 'css',
  'scss', 'vue', 'jsx', 'tsx',
  // config
  'json', 'yaml', 'yml', 'toml', 'ini', 'xml',
  // documents
  'txt', 'md', 'rst', 'pdf', 'doc', 'docx', 'pptx',
  // archives
  'zip', 'tar', 'gz', 'rar', '7z',
  // images
  'png', 'jpg', 'jpeg', 'gif', 'svg', 'webp',
];

const attachmentAllowedExtensionsLabel =
    'py/js/ts/java/cpp/c/go/rs/rb/html/css/scss/vue/jsx/tsx/'
    'json/yaml/yml/toml/ini/xml/txt/md/rst/pdf/doc/docx/pptx/'
    'zip/tar/gz/rar/7z/png/jpg/jpeg/gif/svg/webp';

String attachmentMaxSizeLabel() {
  final mb = attachmentMaxBytes ~/ (1024 * 1024);
  return '${mb}MB';
}

/// Returns a user-facing reason when the file cannot be uploaded, or null when
/// it passes the local pre-check.
String? validateAttachment({required String name, required int size}) {
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  if (size <= 0) return '文件不能为空';
  if (size > attachmentMaxBytes) {
    return '文件 $name 超过 ${attachmentMaxSizeLabel()} 上限';
  }
  if (ext.isEmpty || !attachmentAllowedExtensions.contains(ext)) {
    return '不支持的文件类型${ext.isEmpty ? '' : ' .$ext'}，'
        '允许：$attachmentAllowedExtensionsLabel';
  }
  return null;
}
