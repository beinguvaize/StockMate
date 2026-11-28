import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/features/settings/data/models/business_profile.dart';
import 'package:mobile_app/features/settings/data/shop_address.dart';

/// What came back from Edit business: what was saved.
enum EditBusinessResult { address, details }

/// "Edit business" (approved phone address-02 to 05): the business name, the
/// shop address in five parts plus State, then the contact and tax fields the
/// old sheet had. One "Save changes".
///
/// On a server without the address parts the address stays one field, saved
/// as before.
class EditBusinessScreen extends StatefulWidget {
  final BusinessProfile profile;
  final String tenantId;
  final BusinessSaver saver;
  const EditBusinessScreen(
      {super.key,
      required this.profile,
      required this.tenantId,
      required this.saver});

  @override
  State<EditBusinessScreen> createState() => _EditBusinessScreenState();
}

enum _Fail { none, fields, refused, unconfirmed, notHeld }

class _EditBusinessScreenState extends State<EditBusinessScreen> {
  late final BusinessProfile p = widget.profile;
  late final bool withParts = p.hasAddressParts;
  late final bool older = isOlderShopAddress(p);
  late final AddressParts _start = addressFormFrom(p);

  late final _name = TextEditingController(text: p.name ?? '');
  late final _line1 = TextEditingController(text: _start.line1);
  late final _area = TextEditingController(text: _start.area);
  late final _landmark = TextEditingController(text: _start.landmark);
  late final _city = TextEditingController(text: _start.city);
  late final _pin = TextEditingController(text: _start.pin);
  late final _address = TextEditingController(text: p.address ?? '');
  late final _gstin = TextEditingController(text: p.gstNo ?? '');
  late final _phone = TextEditingController(text: p.phone ?? '');
  late final _email = TextEditingController(text: p.email ?? '');
  late final _currency = TextEditingController(text: p.currency ?? '');
  late String? _state = (p.state ?? '').trim().isEmpty ? null : p.state!.trim();

  bool _tried = false;
  bool _busy = false;
  _Fail _fail = _Fail.none;
  String _reason = '';
  String? _nameError;

  @override
  void dispose() {
    for (final c in [
      _name, _line1, _area, _landmark, _city, _pin, _address, _gstin, _phone,
      _email, _currency
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  AddressParts get _parts => AddressParts(
        line1: _line1.text,
        area: _area.text,
        landmark: _landmark.text,
        city: _city.text,
        pin: _pin.text,
      );

  /// The parts were changed. Only then are they checked and sent: an older
  /// shop changing its phone is not made to add City and PIN first.
  bool get _partsChanged => withParts && _parts.tidied != _start.tidied;
  bool get _stateChanged => (_state ?? '') != (p.state ?? '').trim();

  Map<String, String> get _errors =>
      _tried && _partsChanged ? addressErrors(_parts, _state) : const {};

  String? _orNull(TextEditingController c) =>
      c.text.trim().isEmpty ? null : c.text.trim();

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _tried = true;
      _nameError =
          _name.text.trim().isEmpty ? 'Business name is required.' : null;
    });
    final errs = _partsChanged ? addressErrors(_parts, _state) : const {};
    if (errs.isNotEmpty || _nameError != null) {
      setState(() => _fail = errs.isNotEmpty ? _Fail.fields : _Fail.none);
      return;
    }
    setState(() {
      _busy = true;
      _fail = _Fail.none;
    });
    final details = <String, dynamic>{
      'name': _name.text.trim(),
      'gst_no': _orNull(_gstin),
      'phone': _orNull(_phone),
      'email': _orNull(_email),
      'currency': _orNull(_currency),
      // Only where the server has no parts: there, the line is the address.
      // Where it has parts, sending the line would clear them.
      if (!withParts) 'address': _orNull(_address),
      // State alone (parts untouched) goes with the details; with changed
      // parts it goes through set_shop_address.
      if (withParts && !_partsChanged && _stateChanged && _state != null) ...{
        'state': _state,
        'state_code': stateCodeFor(_state),
      },
    };
    final sendParts = _partsChanged;
    final addressMoved = sendParts ||
        (withParts && _stateChanged) ||
        (!withParts && _address.text.trim() != (p.address ?? '').trim());
    try {
      // The address first: its refusal is in the server's own words.
      if (sendParts) await widget.saver.saveAddress(_parts, _state!);
      await widget.saver.saveDetails(widget.tenantId, details);
      if (!mounted) return;
      Navigator.of(context).pop(
          addressMoved ? EditBusinessResult.address : EditBusinessResult.details);
    } catch (e) {
      debugPrint('[settings] business save failed: $e');
      final o = addressWriteOutcome(e);
      if (!mounted) return;
      setState(() {
        _fail = o.refused ? _Fail.refused : _Fail.unconfirmed;
        _reason = o.reason;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// After a lost reply: read the row and say what the server holds.
  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      final row = await widget.saver.reread(widget.tenantId);
      final held = row != null &&
          row['name'] == _name.text.trim() &&
          (!_partsChanged || rowHolds(row, _parts, _state ?? ''));
      if (!mounted) return;
      if (held) {
        Navigator.of(context).pop(_partsChanged
            ? EditBusinessResult.address
            : EditBusinessResult.details);
        return;
      }
      setState(() {
        _fail = _Fail.notHeld;
        _reason = 'The server does not hold this change.';
      });
    } catch (e) {
      debugPrint('[settings] business re-read failed: $e');
      if (!mounted) return;
      setState(() {
        _fail = _Fail.unconfirmed;
        _reason = addressWriteOutcome(e).reason;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickState() async {
    final picked = await showBlPicker(context,
        title: 'State',
        options: [for (final s in kGstStates) s.$1],
        selected: _state);
    if (picked != null) setState(() => _state = picked);
  }

  Widget _banner() {
    final n = _errors.length;
    switch (_fail) {
      case _Fail.fields:
        if (n == 0) return const SizedBox.shrink();
        return _Note.red(text: TextSpan(text: fixFieldsText(n), style: _Note.bold));
      case _Fail.refused:
        final owner = _reason.toLowerCase().contains('owner');
        return _Note.red(
            text: TextSpan(children: [
          const TextSpan(text: 'Address not saved. ', style: _Note.bold),
          TextSpan(
              text: 'The server said: “$_reason” '
                  '${owner ? 'Ask the owner, or sign in as the owner. ' : ''}'
                  'Your typing is kept.'),
        ]));
      case _Fail.notHeld:
        return _Note.red(
            text: TextSpan(children: [
          const TextSpan(text: 'Not saved. ', style: _Note.bold),
          TextSpan(text: '$_reason Your typing is kept.'),
        ]));
      case _Fail.unconfirmed:
        return _Note.amber(
            text: TextSpan(children: [
          const TextSpan(text: 'Could not confirm the save. ', style: _Note.bold),
          TextSpan(
              text: 'The reply was lost, so the change may have gone through. '
                  'Check again before changing anything. ($_reason)'),
        ]));
      case _Fail.none:
        if (older) {
          return _Note.amber(
              text: const TextSpan(children: [
            TextSpan(text: 'Add City and PIN code. ', style: _Note.bold),
            TextSpan(
                text: 'They are needed for e-way bills. Your old address is '
                    'kept in the first line. Change it only if you want to.'),
          ]));
        }
        return const SizedBox.shrink();
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = _errors;
    final ph = older
        ? (area: 'e.g. Jayanagar', landmark: 'Near a temple, school or bus stop', city: 'e.g. Bengaluru', pin: 'e.g. 560001')
        : (area: 'Area / locality', landmark: 'Near a temple, school or bus stop', city: 'City', pin: 'PIN code');
    const gap = SizedBox(height: 12);
    return Scaffold(
      backgroundColor: Bl.white,
      body: SafeArea(
        child: Column(
          children: [
            const BlBackHeader(title: 'Edit business'),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(18, 4, 18, 24),
                children: [
                  _banner(),
                  _AddrField(
                      label: 'Business name',
                      controller: _name,
                      error: _nameError,
                      capitalization: TextCapitalization.words),
                  const _Eyebrow('Shop address'),
                  if (withParts) ...[
                    _AddrField(
                      label: 'Building / shop no. and street',
                      controller: _line1,
                      error: e['line1'],
                      multiline: older,
                      capitalization: TextCapitalization.words,
                      autofocus: true,
                    ),
                    gap,
                    _AddrField(
                        label: 'Area / locality',
                        hint: ph.area,
                        controller: _area,
                        error: e['area'],
                        capitalization: TextCapitalization.words),
                    gap,
                    _AddrField(
                        label: 'Landmark',
                        optional: true,
                        hint: ph.landmark,
                        controller: _landmark,
                        capitalization: TextCapitalization.sentences),
                    gap,
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _AddrField(
                              label: 'City',
                              hint: ph.city,
                              controller: _city,
                              error: e['city'],
                              capitalization: TextCapitalization.words),
                        ),
                        const SizedBox(width: 10),
                        SizedBox(
                          width: 124,
                          child: _AddrField(
                            label: 'PIN code',
                            hint: ph.pin,
                            controller: _pin,
                            error: e['pin'],
                            helper: '6 digits',
                            keyboardType: TextInputType.number,
                            formatters: [
                              FilteringTextInputFormatter.digitsOnly,
                              LengthLimitingTextInputFormatter(6),
                            ],
                          ),
                        ),
                      ],
                    ),
                    gap,
                    _AddrField(
                      label: 'State',
                      value: _state,
                      hint: 'Choose the state',
                      onTap: _busy ? null : _pickState,
                      error: e['state'],
                      helper: 'Decides CGST and SGST, or IGST, on your bills.',
                    ),
                  ] else
                    _AddrField(
                        label: 'Address',
                        hint: 'Street, City, State',
                        controller: _address,
                        multiline: true,
                        capitalization: TextCapitalization.words),
                  const _Eyebrow('Tax and contact'),
                  _AddrField(
                      label: 'GSTIN',
                      hint: 'e.g. 29ABCDE1234F1Z5',
                      controller: _gstin,
                      capitalization: TextCapitalization.characters),
                  gap,
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 13,
                        child: _AddrField(
                            label: 'Phone',
                            hint: '98765 43210',
                            controller: _phone,
                            keyboardType: TextInputType.phone),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 9,
                        child: _AddrField(
                            label: 'Currency symbol',
                            hint: '₹',
                            controller: _currency),
                      ),
                    ],
                  ),
                  gap,
                  _AddrField(
                      label: 'Email',
                      hint: 'owner@shop.in',
                      controller: _email,
                      keyboardType: TextInputType.emailAddress),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_fail == _Fail.unconfirmed) ...[
                    BlButton('Check again',
                        kind: BlButtonKind.soft,
                        loading: _busy,
                        onTap: _busy ? null : _check),
                    const SizedBox(height: 8),
                  ],
                  BlButton(
                    _fail == _Fail.refused || _fail == _Fail.notHeld
                        ? 'Try again'
                        : 'Save changes',
                    loading: _busy && _fail != _Fail.unconfirmed,
                    onTap: _busy ? null : _save,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Eyebrow extends StatelessWidget {
  final String label;
  const _Eyebrow(this.label);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 18, 2, 8),
        child: Text(label.toUpperCase(), style: Bl.eyebrow),
      );
}

/// The banner at the top of the form (`margin:4px 0 14px`, radius 14).
class _Note extends StatelessWidget {
  final Color bg, fg;
  final IconData icon;
  final TextSpan text;
  const _Note(
      {required this.bg, required this.fg, required this.icon, required this.text});
  const _Note.red({required TextSpan text})
      : this(bg: Bl.redSoft, fg: const Color(0xFF991B1B), icon: Icons.error_outline, text: text);
  const _Note.amber({required TextSpan text})
      : this(bg: Bl.amberSoft, fg: const Color(0xFF7C3D06), icon: Icons.info_outline, text: text);

  static const bold = TextStyle(fontWeight: FontWeight.w600);

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Container(
          margin: const EdgeInsets.fromLTRB(0, 4, 0, 14),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
              color: bg, borderRadius: BorderRadius.circular(14)),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: fg),
              const SizedBox(width: 10),
              Expanded(
                child: Text.rich(text,
                    style: Bl.inter(13, c: fg, h: 1.45)),
              ),
            ],
          ),
        ),
      );
}

/// One labelled well, as drawn: 50 high, radius 14, a 2px ink ring while
/// focused, a soft red ring and the reason under it when wrong.
class _AddrField extends StatefulWidget {
  final String label;
  final String? hint;
  final TextEditingController? controller;
  final String? error;
  final String? helper;
  final bool optional;
  final bool multiline;
  final bool autofocus;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? formatters;
  final TextCapitalization capitalization;
  final String? value;
  final VoidCallback? onTap;
  const _AddrField({
    required this.label,
    this.hint,
    this.controller,
    this.error,
    this.helper,
    this.optional = false,
    this.multiline = false,
    this.autofocus = false,
    this.keyboardType,
    this.formatters,
    this.capitalization = TextCapitalization.none,
    this.value,
    this.onTap,
  });

  @override
  State<_AddrField> createState() => _AddrFieldState();
}

class _AddrFieldState extends State<_AddrField> {
  final _focus = FocusNode();
  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bad = widget.error != null;
    final picker = widget.controller == null;
    // Inset ring: soft red when wrong, 2px ink while focused.
    final Border? ring = bad
        ? Border.all(
            color: const Color(0xFFE7A3A3),
            width: 1.5,
            strokeAlign: BorderSide.strokeAlignInside)
        : _focus.hasFocus
            ? Border.all(
                color: Bl.ink,
                width: 2,
                strokeAlign: BorderSide.strokeAlignInside)
            : null;
    final textStyle = Bl.tight(15.5, w: FontWeight.w500, ls: 0, c: Bl.ink);
    final hintStyle = Bl.tight(15.5,
        w: FontWeight.w500, ls: 0, c: const Color(0xFFA8ADB4));
    final well = Container(
      constraints: const BoxConstraints(minHeight: 50),
      padding: EdgeInsets.symmetric(
          horizontal: 14, vertical: widget.multiline ? 13 : 0),
      alignment: widget.multiline ? Alignment.topLeft : Alignment.centerLeft,
      decoration: BoxDecoration(
        color: bad ? const Color(0xFFFFFBFB) : Bl.wellSoft,
        borderRadius: BorderRadius.circular(14),
        border: ring,
      ),
      child: picker
          ? SizedBox(
              height: 50,
              child: Row(
                children: [
                  Expanded(
                    child: Text(widget.value ?? widget.hint ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: widget.value == null ? hintStyle : textStyle),
                  ),
                  const BlIcon(BlIcons.chevronDown,
                      size: 16, color: Color(0xFF7A8088)),
                ],
              ),
            )
          : TextField(
              controller: widget.controller,
              focusNode: _focus,
              autofocus: widget.autofocus,
              keyboardType: widget.multiline
                  ? TextInputType.multiline
                  : widget.keyboardType,
              inputFormatters: widget.formatters,
              textCapitalization: widget.capitalization,
              minLines: 1,
              maxLines: widget.multiline ? 4 : 1,
              cursorColor: Bl.brand,
              style: textStyle.copyWith(height: 1.4),
              decoration: InputDecoration(
                isCollapsed: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                hintText: widget.hint,
                hintStyle: hintStyle,
                contentPadding: EdgeInsets.symmetric(
                    vertical: widget.multiline ? 0 : 15),
              ),
            ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(children: [
            TextSpan(text: widget.label),
            if (widget.optional)
              TextSpan(
                  text: '  Optional',
                  style: Bl.inter(12, w: FontWeight.w500, c: Bl.mute)),
          ]),
          style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3),
        ),
        const SizedBox(height: 6),
        picker
            ? Semantics(
                button: true,
                label: '${widget.label}, ${widget.value ?? 'not set'}',
                excludeSemantics: true,
                child: BlTap(onTap: widget.onTap, child: well))
            : well,
        if (bad || widget.helper != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(widget.error ?? widget.helper!,
                style: bad
                    ? Bl.inter(12, w: FontWeight.w500, c: Bl.redDeep, h: 1.4)
                    : Bl.inter(12, c: Bl.mute, h: 1.4)),
          ),
      ],
    );
  }
}
