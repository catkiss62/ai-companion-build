import 'package:flutter/material.dart';

import 'singing_request.dart';

typedef SingingTimeRange = ({int startMs, int endMs});

class SingingTimeFields extends StatelessWidget {
  const SingingTimeFields({
    super.key,
    required this.start,
    required this.end,
    required this.onStart,
    required this.onEnd,
  });

  final String start, end;
  final ValueChanged<String> onStart, onEnd;

  static SingingTimeRange? range(String start, String end) {
    final a = parseSingingTime(start), b = parseSingingTime(end);
    return a != null && b != null && b > a ? (startMs: a, endMs: b) : null;
  }

  static const invalidRange = '请按“分:秒”填写，结束时间要晚于开始时间。';

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: TextFormField(
          initialValue: start,
          onChanged: onStart,
          maxLength: 7,
          keyboardType: TextInputType.datetime,
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(
            labelText: '开始（分:秒）',
            hintText: '0:45',
            counterText: '',
          ),
        ),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: TextFormField(
          initialValue: end,
          onChanged: onEnd,
          maxLength: 7,
          keyboardType: TextInputType.datetime,
          decoration: const InputDecoration(
            labelText: '结束（分:秒）',
            hintText: '1:15',
            counterText: '',
          ),
        ),
      ),
    ],
  );
}

Future<SingingTimeRange?> chooseSingingTimes(BuildContext context) {
  var start = '', end = '', invalid = false;
  return showDialog<SingingTimeRange>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('选择演唱片段'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SingingTimeFields(
                start: start,
                end: end,
                onStart: (v) => start = v,
                onEnd: (v) => end = v,
              ),
              if (invalid)
                Text(
                  SingingTimeFields.invalidRange,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () {
              final range = SingingTimeFields.range(start, end);
              if (range == null) {
                setState(() => invalid = true);
              } else {
                Navigator.pop(context, range);
              }
            },
            child: const Text('继续演唱'),
          ),
        ],
      ),
    ),
  );
}
