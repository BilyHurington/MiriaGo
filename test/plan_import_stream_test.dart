import 'package:flutter_test/flutter_test.dart';
import 'package:miriago/plan_transfer/plan_import_stream.dart';

void main() {
  test('reads every chunk, with no size limit', () async {
    expect(
      await readPlanImportStream(
        Stream.fromIterable([
          for (var i = 0; i < 100; i += 1) [1, 2, 3],
        ]),
      ),
      hasLength(300),
    );
  });

  test('does not return a partial package on read failure', () async {
    Stream<List<int>> input() async* {
      yield [1, 2];
      throw StateError('disk unavailable');
    }

    await expectLater(readPlanImportStream(input()), throwsStateError);
  });
}
