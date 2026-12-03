const _monthNames = <String>[
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

String formatTimestamp(int milliseconds) {
  final value = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
  return '${value.year}-${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')} '
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}:'
      '${value.second.toString().padLeft(2, '0')}';
}

String formatShortTimestamp(int milliseconds) {
  final value = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
  return '${value.month}/${value.day} '
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}';
}

DateTime localCalendarDay(int milliseconds) {
  final value = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
  return DateTime(value.year, value.month, value.day);
}

String formatShortDate(DateTime localDate, {DateTime? now}) {
  final reference = (now ?? DateTime.now()).toLocal();
  final month = _monthNames[localDate.month - 1];
  if (localDate.year == reference.year) {
    return '$month ${localDate.day}';
  }
  return '$month ${localDate.day}, ${localDate.year}';
}

String formatDateHeading(DateTime localDate, {DateTime? now}) {
  final reference = (now ?? DateTime.now()).toLocal();
  final today = DateTime(reference.year, reference.month, reference.day);
  final yesterday = today.subtract(const Duration(days: 1));
  if (localDate == today) return 'Today';
  if (localDate == yesterday) return 'Yesterday';
  return formatShortDate(localDate, now: reference);
}

String formatCalloutDate(DateTime localDate, {DateTime? now}) {
  final reference = (now ?? DateTime.now()).toLocal();
  final heading = formatDateHeading(localDate, now: reference);
  final short = formatShortDate(localDate, now: reference);
  if (heading == short) return short;
  return '$heading · $short';
}
