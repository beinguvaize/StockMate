import 'package:http/http.dart' as http;

/// The rows of [rows] a read asks for, as PostgREST would answer it: its
/// filters (eq, lt, gt, in, is null), its order by one column, its range. A
/// column a made-up row does not have is not filtered on.
List<Map<String, dynamic>> askedFor(http.Request r, List<Map<String, dynamic>> rows) {
  const notFilters = {'select', 'order', 'limit', 'offset', 'or'};
  final q = r.url.queryParametersAll;
  bool passes(Map<String, dynamic> row, String column, String filter) {
    if (!row.containsKey(column)) return true;
    final dot = filter.indexOf('.');
    final (op, want, have) = (filter.substring(0, dot), filter.substring(dot + 1), '${row[column]}');
    return switch (op) {
      'eq' => have == want,
      'lt' => have.compareTo(want) < 0,
      'gt' => have.compareTo(want) > 0,
      'is' => row[column] == null,
      'in' => want.substring(1, want.length - 1).replaceAll('"', '').split(',').contains(have),
      _ => throw StateError('no such filter here: $filter'),
    };
  }

  final found = [
    for (final row in rows)
      if (q.entries.every((e) => notFilters.contains(e.key) || e.value.every((f) => passes(row, e.key, f)))) row
  ];
  final order = q['order']?.first.split('.');
  if (order != null) {
    found.sort((a, b) => '${a[order[0]]}'.compareTo('${b[order[0]]}') * (order.contains('desc') ? -1 : 1));
  }
  return found
      .skip(int.parse(q['offset']?.first ?? '0'))
      .take(int.parse(q['limit']?.first ?? '1000').clamp(0, 1000))
      .toList();
}
