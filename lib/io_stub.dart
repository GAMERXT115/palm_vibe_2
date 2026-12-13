import 'dart:async';
import 'dart:typed_data';

class Platform {
  static bool get isWindows => false;
  static bool get isMacOS => false;
  static bool get isLinux => false;
  static bool get isAndroid => false;
  static bool get isIOS => false;
  static String get pathSeparator => '/';
  static String get operatingSystem => 'web';
  static Map<String, String> get environment => const {};
}

class FileSystemEntity {
  final String path;
  FileSystemEntity(this.path);
  Directory get parent => Directory(path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '.');
  Future<bool> exists() async => false;
  bool existsSync() => false;
  Future<void> delete({bool recursive = false}) async {}
  void deleteSync({bool recursive = false}) {}
}

class Directory extends FileSystemEntity {
  Directory(super.path);
  static Directory get systemTemp => Directory('/tmp');
  Future<Directory> create({bool recursive = false}) async => this;
  void createSync({bool recursive = false}) {}
  Future<Directory> rename(String newPath) async => Directory(newPath);
  Directory renameSync(String newPath) => Directory(newPath);
  Stream<FileSystemEntity> list({bool recursive = false}) => const Stream.empty();
  List<FileSystemEntity> listSync({bool recursive = false}) => const [];
}

enum FileMode { read, write, append }

class IOSink {
  void add(List<int> data) {}
  Future<void> flush() async {}
  Future<void> close() async {}
}

class File extends FileSystemEntity {
  File(super.path);
  factory File.fromUri(Uri uri) => File(uri.path);
  Future<int> length() async => 0;
  int lengthSync() => 0;
  DateTime lastModifiedSync() => DateTime.fromMillisecondsSinceEpoch(0);
  Future<File> rename(String newPath) async => File(newPath);
  File renameSync(String newPath) => File(newPath);
  Future<String> readAsString() async => '';
  String readAsStringSync() => '';
  Future<Uint8List> readAsBytes() async => Uint8List(0);
  Uint8List readAsBytesSync() => Uint8List(0);
  Future<File> writeAsString(String contents, {bool flush = false}) async => this;
  void writeAsStringSync(String contents, {bool flush = false}) {}
  Future<File> writeAsBytes(List<int> bytes, {bool flush = false}) async => this;
  void writeAsBytesSync(List<int> bytes, {bool flush = false}) {}
  IOSink openWrite({FileMode mode = FileMode.write}) => IOSink();
}

class ProcessResult {
  final int exitCode = 1;
  final dynamic stdout = '';
  final dynamic stderr = '';
}

enum ProcessStartMode { normal, detached }

class Process {
  static Future<ProcessResult> run(String exe, List<String> args, {bool runInShell = false}) async => ProcessResult();
  static Future<Process> start(String exe, List<String> args, {ProcessStartMode mode = ProcessStartMode.normal}) async => Process();
}

class HttpException implements Exception {
  final String message;
  HttpException(this.message);
}

class HttpHeaders {
  ContentType? contentType;
  void set(String name, Object value) {}
  String? value(String name) => null;
}

class HttpClientResponse extends Stream<List<int>> {
  int get statusCode => 503;
  int get contentLength => 0;
  HttpHeaders get headers => HttpHeaders();
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData, {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      const Stream<List<int>>.empty().listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

class HttpClientRequest {
  HttpHeaders get headers => HttpHeaders();
  void add(List<int> data) {}
  Future<HttpClientResponse> close() async => HttpClientResponse();
}

class HttpClient {
  Duration? connectionTimeout;
  Future<HttpClientRequest> getUrl(Uri url) async => HttpClientRequest();
  Future<HttpClientRequest> postUrl(Uri url) async => HttpClientRequest();
  void close({bool force = false}) {}
}

void exit(int code) {}

class SocketException implements Exception {
  final String message;
  SocketException([this.message = '']);
}

class InternetAddress {
  final String address;
  const InternetAddress(this.address);
  static const InternetAddress loopbackIPv4 = InternetAddress('127.0.0.1');
}

class ContentType {
  static final ContentType html = ContentType();
}

class HttpResponse {
  int statusCode = 200;
  HttpHeaders get headers => HttpHeaders();
  void write(Object? obj) {}
  Future<void> close() async {}
}

class HttpRequest {
  Uri get uri => Uri();
  HttpResponse get response => HttpResponse();
}

class HttpServer extends Stream<HttpRequest> {
  int get port => 0;
  static Future<HttpServer> bind(Object address, int port) async => HttpServer();
  Future<void> close({bool force = false}) async {}
  @override
  StreamSubscription<HttpRequest> listen(void Function(HttpRequest)? onData, {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      const Stream<HttpRequest>.empty().listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}
