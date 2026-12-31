import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/core/utils/barcode.dart';
import 'package:mobile_app/core/widgets/barcode_scanner_screen.dart';
import 'dart:io' show File;

import 'package:image_picker/image_picker.dart' show XFile;
import 'package:mobile_app/features/inventory/data/catalog_lookup.dart';
import 'package:mobile_app/features/inventory/presentation/inventory_screen.dart' show showProductSheet;
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/inventory/presentation/widgets/barcode_fill_card.dart';
import 'package:mobile_app/features/inventory/presentation/widgets/product_photo.dart';
import 'package:mobile_app/core/utils/shop_text_style.dart';

class AddProductScreen extends ConsumerStatefulWidget {
  final Product? product; // non-null = edit mode

  const AddProductScreen({super.key, this.product});

  @override
  ConsumerState<AddProductScreen> createState() => _AddProductScreenState();
}

class _AddProductScreenState extends ConsumerState<AddProductScreen> {
  final _nameController = TextEditingController();
  final _skuController = TextEditingController();
  final _costController = TextEditingController();
  final _sellingController = TextEditingController();
  final _stockController = TextEditingController();
  final _alertController = TextEditingController();
  final _categoryController = TextEditingController();
  final _barcodeController = TextEditingController();
  bool _isLoading = false;

  /// The picture already saved on the product (edit), a newly picked one not
  /// yet uploaded, and whether the owner asked to take the picture off.
  String? _savedPhoto;
  XFile? _newPhoto;
  bool _photoRemoved = false;

  /// What the form showed before anything was typed (edit). The barcode is
  /// read from the server after opening; null until then.
  String _shownCost = '', _shownSelling = '', _shownStock = '';
  String? _shownBarcode;

  Future<void> _choosePhoto() async {
    final has =
        _newPhoto != null ||
        (!_photoRemoved && ProductPicture.hasPhoto(_savedPhoto));
    final choice = await askPhotoChoice(context, canRemove: has);
    if (choice == null || !mounted) return;
    if (choice == PhotoChoice.remove) {
      setState(() {
        _newPhoto = null;
        _photoRemoved = true;
      });
      return;
    }
    try {
      final shot = await pickShrunkPhoto(choice);
      if (shot == null || !mounted) return;
      setState(() {
        _newPhoto = shot;
        _photoRemoved = false;
      });
    } catch (e) {
      debugPrint('[inventory] photo pick failed: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            'Could not open the ${choice == PhotoChoice.camera ? 'camera' : 'gallery'}. ($e)',
          ),
        ),
      );
    }
  }

  Widget _photoTile() {
    final showSaved = !_photoRemoved && ProductPicture.hasPhoto(_savedPhoto);
    final has = _newPhoto != null || showSaved;
    return Center(
      child: Semantics(
        button: true,
        label: has ? 'Change photo' : 'Add photo',
        excludeSemantics: true,
        child: BlTap(
          onTap: _isLoading ? null : _choosePhoto,
          child: DashedOutline(
            color: has ? const Color(0x00FFFFFF) : Bl.brand,
            radius: 22,
            child: Container(
              width: 104,
              height: 104,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: const Color(0xFFFFF8EC),
                borderRadius: BorderRadius.circular(22),
              ),
              child: _newPhoto != null
                  ? Image.file(File(_newPhoto!.path), fit: BoxFit.cover)
                  : showSaved
                  ? Image.network(
                      _savedPhoto!,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const Center(
                        child: BlIcon(
                          '<path d="M4 8h3l2-3h6l2 3h3v11H4z"/><circle cx="12" cy="13" r="3.2"/>',
                          size: 24,
                          color: Color(0xFFB86A0A),
                        ),
                      ),
                    )
                  : Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const BlIcon(
                          '<path d="M4 8h3l2-3h6l2 3h3v11H4z"/><circle cx="12" cy="13" r="3.2"/>',
                          size: 24,
                          color: Color(0xFFB86A0A),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          'Add photo',
                          style: Bl.tight(
                            12.5,
                            w: FontWeight.w600,
                            ls: 0,
                            c: const Color(0xFFB86A0A),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }

  // Read from the phone's own table: the screen may open before anything has
  // loaded the list.
  Future<List<Product>> _shopProducts() {
    final tenantId = ref.read(tenantContextProvider).valueOrNull?.tenantId;
    return ref.read(productRepositoryProvider).getCachedProducts(tenantId: tenantId);
  }

  // An in-store code no product on this phone carries already.
  Future<void> _assignBarcode() async {
    final products = await _shopProducts();
    if (!mounted) return;
    final taken = {for (final p in products) if ((p.barcode ?? '').isNotEmpty) p.barcode!};
    _barcodeController.text = makeInStoreBarcode(taken);
    _barcodeChanged(ownCode: true);
  }

  // ── Barcode fill (approved barcode-fill board). Add only, never on Edit. ──
  //
  // Name and category go into empty fields only; nothing here ever saves.

  LookKind _look = LookKind.nothing;
  CatalogItem? _item;

  /// What we found, as this shop writes it.
  String? _foundName;
  String? _foundCategory;

  /// What we put into a field and what was there before. The field is ours for
  /// as long as it still holds exactly that.
  final _filled = <TextEditingController, ({String value, String before})>{};

  /// The product already carrying this barcode.
  Product? _twin;
  bool _ownCode = false;
  String _barcodeBefore = '';

  /// The text last checked, so leaving the box does not ask again.
  String? _checked;
  Timer? _pause;

  /// Goes up whenever an answer still on its way must be dropped.
  int _asked = 0;

  /// The [_asked] whose answer has not come yet.
  int? _waiting;

  bool _ours(TextEditingController c) =>
      _filled.containsKey(c) && c.text == _filled[c]!.value;

  void _takeBack() {
    for (final c in [..._filled.keys]) {
      if (_ours(c)) c.text = _filled[c]!.before;
    }
    _filled.clear();
  }

  /// The function has answered on this phone before. Until it has, the form
  /// promises nothing and says nothing about a lookup.
  bool get _live => ref.read(catalogServerProvider) == CatalogServer.live;

  /// Never forgets what we filled: whatever is still ours goes back first.
  void _show(LookKind kind) {
    _takeBack();
    _look = kind;
    _item = null;
    _foundName = _foundCategory = null;
    _twin = null;
  }

  void _stopLookup() {
    _pause?.cancel();
    _asked++;
    if (_look == LookKind.looking) {
      _look = LookKind.nothing;
      _checked = null; // never answered: may be asked again
    }
  }

  /// The box holds something else now. [ownCode]: "Make one" made it, so it is
  /// never looked up.
  void _barcodeChanged({bool ownCode = false}) {
    final text = _barcodeController.text;
    final before = _barcodeBefore;
    _barcodeBefore = text;
    if (_isEditMode) {
      setState(() {});
      return;
    }
    if (text == before) return;
    final code = lookupCode(text);
    if (!ownCode && code != null && code == lookupCode(before)) {
      // The same code written another way (a space, a leading 0).
      if (_checked != null) _checked = text.trim();
      setState(() {});
      return;
    }
    // Another barcode is another product: what we filled for the last one goes.
    setState(() {
      _stopLookup();
      _show(LookKind.nothing);
      _ownCode = ownCode;
      _checked = ownCode ? text.trim() : null;
    });
    if (!ownCode && text.trim().isNotEmpty) _pause = Timer(lookupTypingPause, _check);
  }

  Future<void> _check() async {
    final text = _barcodeController.text.trim();
    // Once past this step nothing is filled in: it would go unseen. Nor while a
    // save runs: it would show as filled and not be in the saved row.
    if (_isEditMode || !mounted || _step != 0 || _isLoading || text.isEmpty) return;
    // The same barcode scanned again (another one has cleared this already).
    if (_waiting == _asked || _look == LookKind.found || _look == LookKind.part) return;
    _pause?.cancel();
    final asked = ++_asked;
    bool stale() => !mounted || asked != _asked;
    _checked = text;

    List<Product> products = const [];
    try {
      products = await _shopProducts();
    } catch (e) {
      debugPrint('[inventory] product list not read for the barcode check: $e');
    }
    if (stale()) return;
    final twin = products.where((p) => sameBarcode(text, p.barcode)).firstOrNull;
    if (twin != null) {
      setState(() {
        _show(LookKind.dup);
        _twin = twin;
      });
      return;
    }
    final code = lookupCode(text);
    if (code == null || ref.read(catalogServerProvider) == CatalogServer.missing) return;
    if (ref.read(connectivityProvider).valueOrNull == ConnectivityResult.none) {
      if (_live) setState(() => _show(LookKind.offline));
      return;
    }
    if (_live) setState(() => _show(LookKind.looking));
    final server = ref.read(catalogServerProvider.notifier);
    _waiting = asked;
    final (kind, item) = await lookupBarcode(code, ref.read(catalogAskProvider),
        heard: server.heard);
    if (stale()) return;
    _waiting = null;
    setState(() {
      _show(kind == LookKind.fail && !_live ? LookKind.nothing : kind);
      if (item == null) return;
      final own = shopCategory(item.category, {
        for (final p in products)
          if ((p.category ?? '').trim().isNotEmpty) p.category!.trim(),
      });
      _item = item;
      _foundName = caseName(item.name);
      _foundCategory = own ?? (item.category == null ? null : caseName(item.category!));
      if (_nameController.text.trim().isEmpty) _fill(_nameController, _foundName!);
      // An untouched category shows "Other" but holds nothing yet.
      final noCategory = _categoryController.text.trim().isEmpty;
      if (noCategory && own != null) _fill(_categoryController, own);
      if (noCategory && item.category == null) _look = LookKind.part;
    });
  }

  void _fill(TextEditingController c, String value) {
    _filled[c] = (value: value, before: c.text);
    c.text = value;
  }

  /// Ours in place of what was typed; Undo gives it back.
  Widget _suggestion(TextEditingController c, String? found) {
    if (_look != LookKind.found && _look != LookKind.part) return const SizedBox.shrink();
    if (found == null || c.text.trim() == found || _ours(c)) return const SizedBox.shrink();
    return FillSuggestion(found, onUse: () => setState(() => _fill(c, found)));
  }

  Future<void> _seeTwin(Product product) async {
    FocusScope.of(context).unfocus();
    await showProductSheet(context, product);
    if (mounted) ref.invalidate(productsProvider);
  }

  /// What sits under the barcode box: a hint, the status line, or the card.
  Widget _underBarcode() {
    final item = _item;
    if (_look == LookKind.found && item != null) {
      return BarcodeFillCard(
        name: _foundName!,
        item: item,
        category: _foundCategory,
        onUndo: () => setState(() => _show(LookKind.nothing)),
      );
    }
    if (_look != LookKind.nothing) {
      final twin = _twin;
      return LookStatus(_look, onSee: twin == null ? null : () => _seeTwin(twin));
    }
    final hint = ref.watch(catalogServerProvider) != CatalogServer.live
        ? null
        : _ownCode
        ? 'Your own code. Print it as a label.'
        : _barcodeController.text.isEmpty
        ? 'Scan first. The name and category fill if we find them.'
        : null;
    return hint == null
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(hint, style: Bl.inter(12.5, c: const Color(0xFF7A8088))),
          );
  }

  Future<void> _scanBarcodeIntoField() async {
    final code = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => const BarcodeScannerScreen(title: 'Scan barcode'),
      ),
    );
    if (code != null && code.isNotEmpty && mounted) {
      _barcodeController.text = code;
      _barcodeChanged();
      await _check();
    }
  }

  String _selectedUnit = 'pcs';
  String _selectedTaxSlab = '0% (Exempt)';
  double _taxRate = 0.0;
  double _cessRate = 0.0;
  final _hsnController = TextEditingController();

  // GST rate + Compensation Cess combinations (ad-valorem %). Mirrors the
  // web TAX_SLABS_WITH_CESS so both platforms capture cess at source.
  static const List<Map<String, dynamic>> _taxSlabs = [
    {'label': '0% (Exempt)', 'rate': 0.0, 'cess': 0.0},
    {'label': 'GST 5%', 'rate': 5.0, 'cess': 0.0},
    {'label': 'GST 12%', 'rate': 12.0, 'cess': 0.0},
    {'label': 'GST 18%', 'rate': 18.0, 'cess': 0.0},
    {'label': 'GST 28%', 'rate': 28.0, 'cess': 0.0},
    {'label': 'GST 28% + 1% Cess', 'rate': 28.0, 'cess': 1.0},
    {'label': 'GST 28% + 3% Cess', 'rate': 28.0, 'cess': 3.0},
    {'label': 'GST 28% + 12% Cess', 'rate': 28.0, 'cess': 12.0},
    {'label': 'GST 28% + 15% Cess', 'rate': 28.0, 'cess': 15.0},
    {'label': 'GST 28% + 17% Cess', 'rate': 28.0, 'cess': 17.0},
    {'label': 'GST 28% + 22% Cess', 'rate': 28.0, 'cess': 22.0},
    {'label': 'GST 28% + 60% Cess', 'rate': 28.0, 'cess': 60.0},
  ];

  bool get _isEditMode => widget.product != null;

  @override
  void initState() {
    super.initState();
    // The tag and the suggestion under the name follow what is typed.
    _nameController.addListener(() {
      if (mounted && _item != null) setState(() {});
    });
    final p = widget.product;
    if (p != null) {
      _nameController.text = p.name;
      _savedPhoto = p.image;
      _skuController.text = p.sku ?? '';
      _categoryController.text = p.category ?? '';
      _costController.text = p.costPrice.toStringAsFixed(2);
      _sellingController.text = p.sellingPrice.toStringAsFixed(2);
      _stockController.text = p.stock.toStringAsFixed(0);
      _shownCost = _costController.text;
      _shownSelling = _sellingController.text;
      _shownStock = _stockController.text;
      _selectedUnit = p.unit ?? 'pcs';
      _taxRate = p.taxRate;
      _cessRate = p.cessRate;
      _hsnController.text = p.hsnCode ?? '';
      final match = _taxSlabs.firstWhere(
        (s) => s['rate'] == _taxRate && s['cess'] == _cessRate,
        orElse: () => _taxSlabs.first,
      );
      _selectedTaxSlab = match['label'] as String;
      supabase
          .from('products')
          .select('barcode')
          .isFilter('deleted_at', null)
          .eq('id', p.id)
          .maybeSingle()
          .then((row) {
            if (mounted && row != null && (row['barcode'] ?? '') != '') {
              setState(
                () => _shownBarcode = _barcodeController.text = row['barcode'] as String,
              );
            }
          }, onError: (_) {});
    }
  }

  @override
  void dispose() {
    _pause?.cancel();
    _nameController.dispose();
    _skuController.dispose();
    _costController.dispose();
    _sellingController.dispose();
    _stockController.dispose();
    _alertController.dispose();
    _categoryController.dispose();
    _barcodeController.dispose();
    _hsnController.dispose();
    super.dispose();
  }

  /// The fields changed on this form, by server column name. A box is compared
  /// with what it showed, not with the number behind it: cost shows 2 decimals
  /// and stock none, so an untouched box is not always equal to the figure.
  Map<String, dynamic> _changes(Product p,
      {required String name, required String category, required String? photoUrl}) {
    final sku = _skuController.text.trim();
    final hsn = _hsnController.text.trim();
    bool typed(TextEditingController box, String? shown) =>
        box.text.trim() != (shown ?? '').trim();
    double number(TextEditingController box) => double.tryParse(box.text) ?? 0.0;
    return {
      if (typed(_nameController, p.name)) 'name': name,
      if (typed(_skuController, p.sku)) 'sku': sku,
      if (typed(_categoryController, p.category))
        'category': category.isEmpty ? 'Other' : category,
      if (_selectedUnit != (p.unit ?? 'pcs')) 'unit': _selectedUnit,
      if (typed(_costController, _shownCost)) 'costPrice': number(_costController),
      if (typed(_sellingController, _shownSelling)) 'sellingPrice': number(_sellingController),
      if (typed(_stockController, _shownStock)) 'stock': number(_stockController),
      // One choice on the form: with the rate alone, a cess the server holds
      // and this phone does not would stay on the new rate.
      if (_taxRate != p.taxRate || _cessRate != p.cessRate) ...{
        'taxRate': _taxRate,
        'cess_rate': _cessRate,
      },
      if (typed(_hsnController, p.hsnCode)) 'hsn_code': hsn.isEmpty ? null : hsn,
      if (photoUrl != p.image) 'image': photoUrl,
    };
  }

  Future<void> _submit() async {
    if (_nameController.text.isEmpty || _skuController.text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Name and SKU required'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final tenantCtx = ref.read(tenantContextProvider).valueOrNull;
    final repo = ref.read(productRepositoryProvider);

    setState(() {
      _stopLookup();
      _isLoading = true;
    });
    // The picture goes up first so its address can be saved with the product.
    // A failed upload does not stop the product being saved: it is saved with
    // the picture it had, and the reason is shown.
    String? photoUrl = _photoRemoved ? null : _savedPhoto;
    String? photoProblem;
    if (_newPhoto != null) {
      try {
        if (tenantCtx == null) {
          throw Exception('Could not tell which shop this is. Sign in again.');
        }
        photoUrl = await uploadProductPhoto(_newPhoto!, tenantCtx.tenantId);
      } catch (e) {
        debugPrint('[inventory] photo upload failed: $e');
        photoProblem = '$e';
      }
    }
    // Name and category in the shop's Text style, before the row is sent or
    // queued (the blur already did this on screen; this is the safety net).
    final name = caseName(_nameController.text.trim());
    final category = caseName(_categoryController.text.trim());
    try {
      if (_isEditMode) {
        // Edit mode — update via repository (offline-first)
        await repo.updateProduct(
          widget.product!,
          _changes(widget.product!, name: name, category: category, photoUrl: photoUrl),
        );
        // The barcode is sent here; the local copy gets it with the next sync.
        final bc = _barcodeController.text.trim();
        if (bc != (_shownBarcode ?? '').trim()) {
          await supabase
              .from('products')
              .update({'barcode': bc.isEmpty ? null : bc})
              .eq('id', widget.product!.id);
        }
      } else {
        // Add mode — insert via Supabase directly.
        // Column names are camelCase to match the products table
        // (costPrice/sellingPrice/lowStockThreshold/taxRate/taxSlab); snake_case
        // keys 404 in the PostgREST schema cache (PGRST204). id is a text PK with
        // no default, so generate it the same way the web app does.
        final id = newId('PROD');
        await supabase.from('products').insert({
          'id': id,
          'name': name,
          'sku': _skuController.text.trim(),
          'costPrice': double.tryParse(_costController.text) ?? 0.0,
          'sellingPrice': double.tryParse(_sellingController.text) ?? 0.0,
          'stock': double.tryParse(_stockController.text) ?? 0.0,
          'lowStockThreshold': double.tryParse(_alertController.text) ?? 10.0,
          'category': category.isEmpty ? 'Other' : category,
          'unit': _selectedUnit,
          'taxRate': _taxRate,
          'taxSlab': _selectedTaxSlab,
          'cess_rate': _cessRate,
          'hsn_code': _hsnController.text.trim().isEmpty
              ? null
              : _hsnController.text.trim(),
          'barcode': _barcodeController.text.trim().isEmpty
              ? null
              : _barcodeController.text.trim(),
          'image': photoUrl,
          'tenant_id': tenantCtx?.tenantId,
        });
      }

      if (mounted) {
        ref.invalidate(productsProvider);
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              photoProblem == null
                  ? (_isEditMode ? 'Product updated' : 'Product added')
                  : '${_isEditMode ? 'Product updated' : 'Product added'}, but the photo did not upload. Open the product and add it again. ($photoProblem)',
            ),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: photoProblem == null ? 4 : 9),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'May not have saved. Check the product list before trying again. ($e)',
            ),
            backgroundColor: Bl.redDeep,
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 8),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  int _step = 0;

  static const _units = ['pcs', 'kg', 'ltr', 'box', 'set', 'dozen'];

  void _toast(String msg) => ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
  );

  void _next() {
    if (_step == 0 &&
        (_nameController.text.trim().isEmpty ||
            _skuController.text.trim().isEmpty)) {
      _toast('Enter the product name and SKU first.');
      return;
    }
    if (_step < 2) {
      FocusScope.of(context).unfocus();
      setState(() {
        _stopLookup();
        _step++;
      });
    } else {
      _submit();
    }
  }

  void _back() {
    if (_step == 0) {
      Navigator.maybePop(context);
    } else {
      setState(() => _step--);
    }
  }

  Future<void> _pickCategory() async {
    final known = <String>{
      'Other',
      for (final p
          in ref.read(productsProvider).valueOrNull ?? const <Product>[])
        if ((p.category ?? '').trim().isNotEmpty) p.category!.trim(),
    }.toList()..sort();
    const addNew = 'New category…';
    final picked = await showBlPicker(
      context,
      title: 'Category',
      options: [...known, addNew],
      selected: _categoryController.text.trim().isEmpty
          ? 'Other'
          : _categoryController.text.trim(),
    );
    if (picked == null || !mounted) return;
    if (picked != addNew) {
      setState(() => _categoryController.text = picked);
      return;
    }
    final ctrl = TextEditingController();
    final name = await showBlCustomDialog<String>(
      context: context,
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('New category', style: Bl.tight(16, w: FontWeight.w700)),
          BlField(
            cased: true,
            label: 'Name',
            hint: 'e.g. Groceries',
            controller: ctrl,
            capitalization: TextCapitalization.words,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: BlButton(
                  'Cancel',
                  kind: BlButtonKind.soft,
                  onTap: () => Navigator.pop(ctx),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: BlButton(
                  'Use it',
                  onTap: () => Navigator.pop(ctx, ctrl.text.trim()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
    if (name != null && name.isNotEmpty && mounted) {
      // The shop's Text style, and an existing category matched whatever its
      // case ("dairy" picks "Dairy" instead of making a second one).
      final cased = caseName(name);
      final existing = known.where((k) => k.toLowerCase() == cased.toLowerCase());
      setState(() => _categoryController.text = existing.isNotEmpty ? existing.first : cased);
    }
  }

  Future<void> _pickTax() async {
    final picked = await showBlPicker(
      context,
      title: 'Tax slab (GST + Cess)',
      options: _taxSlabs.map((m) => m['label'].toString()).toList(),
      selected: _selectedTaxSlab,
    );
    if (picked == null || !mounted) return;
    final slab = _taxSlabs.firstWhere(
      (s) => s['label'] == picked,
      orElse: () => _taxSlabs.first,
    );
    setState(() {
      _selectedTaxSlab = picked;
      _taxRate = (slab['rate'] as num).toDouble();
      _cessRate = (slab['cess'] as num).toDouble();
    });
  }

  static final _money = [
    FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d{0,2}')),
  ];

  Widget _nameField() => BlField(
    cased: true,
    label: 'Product name',
    hint: 'e.g. Premium Basmati Rice',
    controller: _nameController,
    capitalization: TextCapitalization.words,
    tag: _ours(_nameController) ? const FilledTag() : null,
  );

  List<Widget> _detailsStep() => [
    _barcodeField(),
    // One place in the list each, filled or not: a field that moves up or down
    // the list is built again and loses what is being typed.
    _isEditMode ? const SizedBox.shrink() : _underBarcode(),
    const SizedBox(height: 12),
    _photoTile(),
    _nameField(),
    _suggestion(_nameController, _foundName),
    BlField(
      label: 'SKU',
      hint: 'e.g. RICE-5KG-001',
      controller: _skuController,
      capitalization: TextCapitalization.characters,
    ),
    BlField(
      label: 'Category',
      value: _categoryController.text.trim().isEmpty
          ? 'Other'
          : _categoryController.text.trim(),
      onTap: _pickCategory,
      tag: _ours(_categoryController) ? const FilledTag() : null,
    ),
    _suggestion(_categoryController, _foundCategory),
  ];

  // Leaving the box checks at once. A scanner's Enter leaves the box too; it
  // saves nothing.
  Widget _barcodeField() => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (inside) {
      if (inside) return;
      if (_checked != _barcodeController.text.trim() || _look == LookKind.offline) _check();
    },
    child: BlField(
      label: 'Barcode',
      hint: 'Scan or type',
      controller: _barcodeController,
      keyboardType: TextInputType.number,
      onChanged: (_) => _barcodeChanged(),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          BlTap(
            label: 'Make a barcode',
            onTap: _assignBarcode,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
              child: Text(
                'Make one',
                style: Bl.tight(
                  12.5,
                  w: FontWeight.w600,
                  ls: 0,
                  c: const Color(0xFFB86A0A),
                ),
              ),
            ),
          ),
          BlTap(
            label: 'Scan barcode',
            onTap: _scanBarcodeIntoField,
            child: Padding(
              padding: const EdgeInsets.all(7),
              child: Container(
                width: 30,
                height: 30,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: Bl.well,
                  shape: BoxShape.circle,
                ),
                child: const BlIcon(BlIcons.scan, size: 14),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  List<Widget> _pricingStep() {
    final cost = double.tryParse(_costController.text) ?? 0;
    final sell = double.tryParse(_sellingController.text) ?? 0;
    final has = cost > 0 && sell > 0;
    final margin = has ? (sell - cost) / sell * 100 : 0.0;
    final bad = has && sell <= cost;
    return [
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: BlField(
              label: 'Cost price',
              hint: '0.00',
              prefix: '₹',
              controller: _costController,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: _money,
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: BlField(
              label: 'Selling price',
              hint: '0.00',
              prefix: '₹',
              controller: _sellingController,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: _money,
              onChanged: (_) => setState(() {}),
            ),
          ),
        ],
      ),
      Container(
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: bad ? const Color(0xFFFFF8E1) : const Color(0xFFF1F8F3),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            BlIcon(
              '<path d="M4 17l6-6 4 4 6-8"/>',
              size: 15,
              color: bad ? const Color(0xFF6B4E00) : const Color(0xFF17663A),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                !has
                    ? 'Your margin shows here once both prices are filled.'
                    : bad
                    ? 'Selling at or below cost. You make nothing on this item.'
                    : 'Margin ${margin.toStringAsFixed(1)}% · you make ₹${(sell - cost).toStringAsFixed(2)} on each.',
                style: Bl.inter(
                  12.5,
                  w: FontWeight.w500,
                  c: bad ? const Color(0xFF6B4E00) : const Color(0xFF17663A),
                ),
              ),
            ),
          ],
        ),
      ),
      BlField(
        label: 'Tax slab (GST + Cess)',
        value: _selectedTaxSlab,
        onTap: _pickTax,
      ),
      BlField(
        label: 'HSN / SAC code',
        hint: 'e.g. 39231090',
        controller: _hsnController,
        keyboardType: TextInputType.number,
      ),
    ];
  }

  List<Widget> _stockStep() => [
    BlField(
      label: 'Current stock',
      hint: '0',
      controller: _stockController,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
    ),
    // The alert level is set when the product is created; the app has no
    // way to change it afterwards yet, so it is not offered on edit.
    if (!_isEditMode)
      BlField(
        label: 'Low stock alert',
        hint: '10',
        controller: _alertController,
        keyboardType: TextInputType.number,
        helper: 'We mark the product Low when stock falls to this number.',
      ),
    Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Text(
        'Unit of measure',
        style: Bl.tight(13, w: FontWeight.w600, ls: 0, c: Bl.ink3),
      ),
    ),
    BlChoicePills(
      options: [..._units, if (!_units.contains(_selectedUnit)) _selectedUnit],
      selected: _selectedUnit,
      onChanged: (v) => setState(() => _selectedUnit = v),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    // Kept alive, so a barcode check knows at once whether there is internet.
    if (!_isEditMode) ref.watch(connectivityProvider);
    const questions = [
      'What are you adding?',
      'Set the price',
      'How much do you have?',
    ];
    return PopScope(
      canPop: _step == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: BlStepFrame(
        title: _isEditMode ? 'Edit Product' : 'Add Product',
        step: _step,
        stepNames: const ['Details', 'Pricing', 'Stock'],
        question: _isEditMode && _step == 0
            ? 'What is this product?'
            : questions[_step],
        onBack: _back,
        loading: _isLoading,
        onNext: _isLoading ? null : _next,
        buttonLabel: switch (_step) {
          0 => 'Next: pricing',
          1 => 'Next: stock',
          _ => _isEditMode ? 'Save changes' : 'Add to inventory',
        },
        children: switch (_step) {
          0 => _detailsStep(),
          1 => _pricingStep(),
          _ => _stockStep(),
        },
      ),
    );
  }
}
