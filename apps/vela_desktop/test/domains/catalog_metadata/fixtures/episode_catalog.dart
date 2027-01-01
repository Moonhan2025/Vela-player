import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const root = 'https://mirror.example.org/bgm';

Map<String, Object> ep(int n) => {'name': 'ep', 'id': n, 'sort': n, 'type': 0};

http.Response page(int id) => http.Response(
  jsonEncode({
    'total': 1,
    'data': [ep(id)],
  }),
  200,
);

Directory temp() {
  final d = Directory.systemTemp.createTempSync();
  addTearDown(() => d.delete(recursive: true));
  return d;
}
