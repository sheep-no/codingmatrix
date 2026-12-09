/// A158: snapshot tags like `agent-desktop-1795415396973-110317-3ff48a86`
/// wrap onto a second line that begins with a dangling `-110317-3ff48a86`.
/// Keep the head and the unique tail so the tag stays identifiable on one line;
/// callers show the full value via tooltip.
String shortSnapshotTag(String tag) {
  const head = 12;
  const tail = 8;
  if (tag.length <= head + tail + 1) return tag;
  return '${tag.substring(0, head)}…${tag.substring(tag.length - tail)}';
}
