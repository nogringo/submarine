import 'package:material_ui/material_ui.dart';

/// Opens a menu of [items] where the pointer clicked the row of [context], or
/// over the row after a long press.
Future<T?> showRowMenu<T>(
  BuildContext context, {
  Offset? pointer,
  required List<PopupMenuEntry<T>> items,
}) {
  final overlay =
      Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  final row = context.findRenderObject()! as RenderBox;
  final anchor = pointer != null
      ? pointer & Size.zero
      : row.localToGlobal(Offset.zero) & row.size;
  return showMenu<T>(
    context: context,
    position: RelativeRect.fromRect(
      anchor.shift(-overlay.localToGlobal(Offset.zero)),
      Offset.zero & overlay.size,
    ),
    items: items,
  );
}
