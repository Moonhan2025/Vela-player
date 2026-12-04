import 'package:meta/meta.dart';

/// Ordered arguments delivered to the Dart entry point or an instance receiver.
@immutable
class SingleInstanceLaunchPayload {
  SingleInstanceLaunchPayload(Iterable<String> arguments)
    : arguments = List<String>.unmodifiable(arguments);

  final List<String> arguments;
}

/// Dispatches a launch to the application's existing open-file workflow.
abstract interface class SingleInstanceStartupService {
  Future<void> dispatch(SingleInstanceLaunchPayload payload);
}
