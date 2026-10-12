import "dart:io";

import "package:flavd/cli/flavd_cli.dart";

/// Entry point of the `flavd` command line tool.
///
/// Must not import Flutter (directly or transitively) so that it can be built
/// with `dart compile exe bin/flavd.dart`.
Future<void> main(List<String> arguments) async {
  exitCode = await runCli(arguments);
}
