/// A short, friendly "time ago" label ("just now", "2 h ago", "3 d ago").
String relativeTime(DateTime then, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(then);
  if (d.isNegative || d.inSeconds < 45) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} m ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays < 7) return '${d.inDays} d ago';
  if (d.inDays < 30) return '${(d.inDays / 7).floor()} w ago';
  if (d.inDays < 365) return '${(d.inDays / 30).floor()} mo ago';
  return '${(d.inDays / 365).floor()} y ago';
}
