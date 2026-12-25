import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

const root = BangumiSubjectCandidate(id: 1, name: 'Alpha', nameCn: '');

http.Response reply(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
