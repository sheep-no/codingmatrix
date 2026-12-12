import 'package:flutter_riverpod/flutter_riverpod.dart';

/// True while a PPT deck is being generated in the background.
///
/// The PPT page lives in the shell's [IndexedStack], so leaving it keeps the
/// poll alive. The shell reads this flag to keep a visible entry back to the
/// running generation instead of silently dropping into Agent home.
final pptGenerationBusyProvider = StateProvider<bool>((ref) => false);
