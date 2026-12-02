import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../capabilities/east8_time.dart';
import '../../services/campus_settings_service.dart';
import '../../services/logging/logger.dart';
import '../../services/privacy_agreement_service.dart';
import '../../widgets/adaptive_feedback.dart';
import '../../widgets/app_bottom_sheet.dart';
import 'plate_report_models.dart';
import 'plate_report_service.dart';

enum _PlateMode { report, query }

class PlateReportPage extends StatefulWidget {
  const PlateReportPage({
    super.key,
    this.serviceForTesting,
    this.readDefaultCampusForTesting,
  });

  final PlateReportService? serviceForTesting;
  final Future<String> Function()? readDefaultCampusForTesting;

  @override
  State<PlateReportPage> createState() => _PlateReportPageState();
}

class _PlateReportPageState extends State<PlateReportPage> {
  static final Uri _sourceRepoUri = Uri.parse(
    'https://github.com/Qishihe/longsong-chd-charger',
  );

  late final PlateReportService _service;
  late final bool _ownsService;

  final _reportBodyController = TextEditingController();
  final _queryBodyController = TextEditingController();
  final _reportBodyFocus = FocusNode();
  final _queryBodyFocus = FocusNode();

  int _generation = 0;
  _PlateMode _mode = _PlateMode.report;
  String _reportPrefix = kPlateProvincePrefixes.first;
  String _queryPrefix = kPlateProvincePrefixes.first;

  bool _loadingConfig = true;
  PlateConfig? _config;
  String? _configError;
  bool _consentBlocked = false;

  String? _selectedReason;
  String? _selectedCampus;

  bool _submittingReport = false;
  String? _reportSuccessMessage;
  String? _reportErrorMessage;

  bool _queryingPlate = false;
  PlateQueryResult? _queryResult;
  String? _queryErrorMessage;

  @override
  void initState() {
    super.initState();
    _ownsService = widget.serviceForTesting == null;
    _service = widget.serviceForTesting ?? PlateReportService();
    PrivacyAgreementService.revision.addListener(_onPrivacyChanged);
    unawaited(_loadConfig());
  }

  @override
  void dispose() {
    PrivacyAgreementService.revision.removeListener(_onPrivacyChanged);
    _generation++;
    _reportBodyController.dispose();
    _queryBodyController.dispose();
    _reportBodyFocus.dispose();
    _queryBodyFocus.dispose();
    if (_ownsService) _service.close();
    super.dispose();
  }

  void _onPrivacyChanged() {
    _generation++;
    if (!mounted) return;
    _reportBodyController.clear();
    _queryBodyController.clear();
    setState(() {
      _reportPrefix = kPlateProvincePrefixes.first;
      _queryPrefix = kPlateProvincePrefixes.first;
      _config = null;
      _configError = null;
      _consentBlocked = false;
      _submittingReport = false;
      _reportSuccessMessage = null;
      _reportErrorMessage = null;
      _queryingPlate = false;
      _queryResult = null;
      _queryErrorMessage = null;
    });
    unawaited(_loadConfig());
  }

  Future<String> _readDefaultCampus() async {
    try {
      final reader =
          widget.readDefaultCampusForTesting ?? campusSettingsService.read;
      return await reader();
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '读取默认校区失败',
      );
      return CampusSettingsService.defaultCampusId;
    }
  }

  Future<void> _loadConfig() async {
    final generation = _generation;
    setState(() {
      _loadingConfig = true;
      _configError = null;
      _consentBlocked = false;
    });

    try {
      final results = await Future.wait<Object>([
        _service.fetchConfig(),
        _readDefaultCampus(),
      ]);
      if (!mounted || generation != _generation) return;
      final config = results[0] as PlateConfig;
      final defaultCampus = results[1] as String;
      setState(() {
        _loadingConfig = false;
        _config = config;
        _selectedReason = _resolveSelection(
          _selectedReason,
          config.reasons,
          preferredKey: null,
        );
        _selectedCampus = _resolveSelection(
          _selectedCampus,
          config.campuses,
          preferredKey: defaultCampus,
          fallbackKey: CampusSettingsService.defaultCampusId,
        );
      });
    } on PlateException catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loadingConfig = false;
        _consentBlocked = error.code == PlateErrorCode.consentRequired;
        _configError = error.message;
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '加载违规车牌配置失败',
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _loadingConfig = false;
        _configError = '加载失败，请稍后重试。';
      });
    }
  }

  String? _resolveSelection(
    String? current,
    List<PlateOption> options, {
    required String? preferredKey,
    String? fallbackKey,
  }) {
    if (options.isEmpty) return null;
    if (current != null && options.any((item) => item.key == current)) {
      return current;
    }
    if (preferredKey != null &&
        options.any((item) => item.key == preferredKey)) {
      return preferredKey;
    }
    if (fallbackKey != null && options.any((item) => item.key == fallbackKey)) {
      return fallbackKey;
    }
    return options.first.key;
  }

  Future<void> _submitReport() async {
    if (_submittingReport) return;
    final config = _config;
    if (config == null || !config.enabled) return;

    final rawBody = _reportBodyController.text;
    final combined = normalizePlate('$_reportPrefix$rawBody');
    if (!isValidPlate(combined)) {
      setState(() {
        _reportSuccessMessage = null;
        _reportErrorMessage = '请输入完整车牌号（首字加 5 至 8 位字母数字）。';
      });
      return;
    }

    final reason = _selectedReason ?? config.reasons.firstOrNull?.key ?? '';
    final campus = _selectedCampus ?? config.campuses.firstOrNull?.key ?? '';
    if (reason.isEmpty || campus.isEmpty) {
      setState(() {
        _reportSuccessMessage = null;
        _reportErrorMessage = '请选择事由与校区。';
      });
      return;
    }

    final generation = _generation;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _submittingReport = true;
      _reportSuccessMessage = null;
      _reportErrorMessage = null;
    });

    try {
      final result = await _service.submitReport(
        plate: combined,
        reason: reason,
        campus: campus,
      );
      if (!mounted || generation != _generation) return;
      _reportBodyController.clear();
      setState(() {
        _submittingReport = false;
        _reportSuccessMessage =
            '已登记，该车近 ${result.queryDays} 天累计 ${result.total} 次';
      });
    } on PlateException catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _submittingReport = false;
        _reportErrorMessage = error.message;
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '提交违规车牌登记失败',
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _submittingReport = false;
        _reportErrorMessage = '操作未成功，请稍后重试。';
      });
    }
  }

  Future<void> _queryPlate() async {
    if (_queryingPlate) return;
    final config = _config;
    if (config == null || !config.enabled) return;

    final rawBody = _queryBodyController.text;
    final combined = normalizePlate('$_queryPrefix$rawBody');
    if (!isValidPlate(combined)) {
      setState(() {
        _queryResult = null;
        _queryErrorMessage = '请输入完整车牌号（首字加 5 至 8 位字母数字）。';
      });
      return;
    }

    final generation = _generation;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _queryingPlate = true;
      _queryResult = null;
      _queryErrorMessage = null;
    });

    try {
      final result = await _service.queryPlate(combined);
      if (!mounted || generation != _generation) return;
      setState(() {
        _queryingPlate = false;
        _queryResult = result;
      });
    } on PlateException catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _queryingPlate = false;
        _queryErrorMessage = error.message;
      });
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '查询违规车牌次数失败',
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _queryingPlate = false;
        _queryErrorMessage = '查询未成功，请稍后重试。';
      });
    }
  }

  void _updateQueryInput({String? prefix}) {
    setState(() {
      _queryPrefix = prefix ?? _queryPrefix;
      _queryResult = null;
      _queryErrorMessage = null;
    });
  }

  Future<void> _pickPrefix({
    required String currentPrefix,
    required ValueChanged<String> onSelected,
  }) async {
    final chosen = await showAppBottomSheet<String>(
      context: context,
      scrollBody: true,
      builder: (context) => _PlatePrefixSheet(currentPrefix: currentPrefix),
    );
    if (!mounted || chosen == null || chosen == currentPrefix) return;
    onSelected(chosen);
  }

  Future<void> _showSourceDialog() async {
    await showDialog<void>(
      context: context,
      builder:
          (dialogContext) => AlertDialog(
            title: const Text('关于来源'),
            content: const Text(
              '本功能的数据与登记服务来自长安大学充电桩公益项目（chd-charge.pages.dev）。',
            ),
            actions: [
              TextButton(
                onPressed: () => _openSourceRepo(dialogContext),
                child: const Text('查看 GitHub'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
    );
  }

  Future<void> _openSourceRepo(BuildContext dialogContext) async {
    var opened = false;
    try {
      opened = await launchUrl(
        _sourceRepoUri,
        mode: LaunchMode.externalApplication,
      );
    } catch (diagnosticError, diagnosticStack) {
      AppLogger.error(
        diagnosticError,
        stackTrace: diagnosticStack,
        context: '打开来源仓库链接失败',
      );
    }
    if (!opened && mounted) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(content: Text('无法打开链接')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('违规车牌登记'),
        actions: [
          IconButton(
            tooltip: '关于来源',
            icon: const Icon(Icons.info_outline),
            onPressed: _showSourceDialog,
          ),
        ],
      ),
      body: SafeArea(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loadingConfig) {
      return const AdaptiveLoadingState();
    }
    if (_configError != null) {
      return AdaptiveErrorState(
        title: _consentBlocked ? '请先同意用户协议' : _configError!,
        onRetry: _loadConfig,
      );
    }
    final config = _config;
    if (config == null || !config.enabled) {
      return AdaptiveStatusState(
        icon: Icons.block_outlined,
        message: '该功能暂未开放，请稍后再试。',
        action: FilledButton.icon(
          onPressed: _loadConfig,
          icon: const Icon(Icons.refresh),
          label: const Text('刷新'),
        ),
      );
    }

    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<_PlateMode>(
                  showSelectedIcon: false,
                  style: SegmentedButton.styleFrom(
                    minimumSize: const Size(0, 48),
                  ),
                  segments: const <ButtonSegment<_PlateMode>>[
                    ButtonSegment<_PlateMode>(
                      value: _PlateMode.report,
                      label: Text('登记'),
                    ),
                    ButtonSegment<_PlateMode>(
                      value: _PlateMode.query,
                      label: Text('查询'),
                    ),
                  ],
                  selected: <_PlateMode>{_mode},
                  onSelectionChanged: (selection) {
                    setState(() => _mode = selection.first);
                  },
                ),
              ),
              const SizedBox(height: 16),
              if (_mode == _PlateMode.report)
                _buildReportSection(context, config)
              else
                _buildQuerySection(context, config),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  '统计与保留近 ${config.queryDays} 天记录，不上传照片。'
                  '同一车牌每日最多登记 ${config.maxPerDay} 次；'
                  '每台设备每日最多登记 ${config.reportLimit} 次、'
                  '查询 ${config.queryLimit} 次，次日重置。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReportSection(BuildContext context, PlateConfig config) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          elevation: 0,
          color: theme.colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _PlateInputRow(
                  prefix: _reportPrefix,
                  controller: _reportBodyController,
                  focusNode: _reportBodyFocus,
                  enabled: !_submittingReport,
                  onPickPrefix:
                      () => _pickPrefix(
                        currentPrefix: _reportPrefix,
                        onSelected:
                            (value) => setState(() => _reportPrefix = value),
                      ),
                  onPrefixChanged:
                      (value) => setState(() => _reportPrefix = value),
                  onBodyChanged: () => setState(() {}),
                  onSubmitted: _submitReport,
                ),
                const SizedBox(height: 16),
                Text('事由', style: theme.textTheme.titleSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final option in config.reasons)
                      ChoiceChip(
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                        label: Text(option.name),
                        selected: _selectedReason == option.key,
                        onSelected:
                            _submittingReport
                                ? null
                                : (_) => setState(
                                  () => _selectedReason = option.key,
                                ),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                Text('校区', style: theme.textTheme.titleSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final option in config.campuses)
                      ChoiceChip(
                        materialTapTargetSize: MaterialTapTargetSize.padded,
                        label: Text(option.name),
                        selected: _selectedCampus == option.key,
                        onSelected:
                            _submittingReport
                                ? null
                                : (_) => setState(
                                  () => _selectedCampus = option.key,
                                ),
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: _submittingReport ? null : _submitReport,
                  child:
                      _submittingReport
                          ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Text('提交登记'),
                ),
              ],
            ),
          ),
        ),
        if (_reportErrorMessage != null) ...[
          const SizedBox(height: 12),
          _FeedbackCard(message: _reportErrorMessage!, isError: true),
        ] else if (_reportSuccessMessage != null) ...[
          const SizedBox(height: 12),
          _FeedbackCard(message: _reportSuccessMessage!, isError: false),
        ],
      ],
    );
  }

  Widget _buildQuerySection(BuildContext context, PlateConfig config) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          elevation: 0,
          color: theme.colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _PlateInputRow(
                  prefix: _queryPrefix,
                  controller: _queryBodyController,
                  focusNode: _queryBodyFocus,
                  enabled: !_queryingPlate,
                  onPickPrefix:
                      () => _pickPrefix(
                        currentPrefix: _queryPrefix,
                        onSelected: (value) => _updateQueryInput(prefix: value),
                      ),
                  onPrefixChanged: (value) => _updateQueryInput(prefix: value),
                  onBodyChanged: _updateQueryInput,
                  onSubmitted: _queryPlate,
                ),
                const SizedBox(height: 20),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: _queryingPlate ? null : _queryPlate,
                  child:
                      _queryingPlate
                          ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Text('查询次数'),
                ),
              ],
            ),
          ),
        ),
        if (_queryErrorMessage != null) ...[
          const SizedBox(height: 12),
          _FeedbackCard(message: _queryErrorMessage!, isError: true),
        ] else if (_queryResult != null) ...[
          const SizedBox(height: 12),
          _QueryResultCard(result: _queryResult!, config: config),
        ],
      ],
    );
  }
}

class _PlateInputRow extends StatelessWidget {
  const _PlateInputRow({
    required this.prefix,
    required this.controller,
    required this.focusNode,
    required this.enabled,
    required this.onPickPrefix,
    required this.onPrefixChanged,
    required this.onBodyChanged,
    required this.onSubmitted,
  });

  final String prefix;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;
  final VoidCallback onPickPrefix;
  final ValueChanged<String> onPrefixChanged;
  final VoidCallback onBodyChanged;
  final VoidCallback onSubmitted;

  void _handleChanged(String raw) {
    final split = splitPlateInput(raw);
    if (split.prefix != null) {
      onPrefixChanged(split.prefix!);
    }
    if (split.body != raw) {
      final previousOffset = controller.selection.baseOffset;
      final nextOffset =
          split.prefix != null || previousOffset < 0
              ? split.body.length
              : math.min(previousOffset, split.body.length);
      controller.value = TextEditingValue(
        text: split.body,
        selection: TextSelection.collapsed(offset: nextOffset),
      );
    }
    onBodyChanged();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(64, 56),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          onPressed: enabled ? onPickPrefix : null,
          child: Semantics(
            label: '车牌首字，当前$prefix',
            excludeSemantics: true,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(prefix, style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(width: 2),
                const Icon(Icons.arrow_drop_down, size: 20),
              ],
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            textInputAction: TextInputAction.done,
            onChanged: _handleChanged,
            onSubmitted: (_) => onSubmitted(),
            decoration: InputDecoration(
              labelText: '车牌号',
              hintText: '如 A12345',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              suffixIcon:
                  controller.text.isEmpty
                      ? null
                      : IconButton(
                        tooltip: '清空',
                        icon: const Icon(Icons.close),
                        onPressed:
                            enabled
                                ? () {
                                  controller.clear();
                                  onBodyChanged();
                                }
                                : null,
                      ),
            ),
          ),
        ),
      ],
    );
  }
}

class _PlatePrefixSheet extends StatefulWidget {
  const _PlatePrefixSheet({required this.currentPrefix});

  final String currentPrefix;

  @override
  State<_PlatePrefixSheet> createState() => _PlatePrefixSheetState();
}

class _PlatePrefixSheetState extends State<_PlatePrefixSheet> {
  final _customController = TextEditingController();
  String? _customError;

  @override
  void dispose() {
    _customController.dispose();
    super.dispose();
  }

  void _confirmCustom() {
    final text = _customController.text.trim();
    if (!isSingleChineseChar(text)) {
      setState(() => _customError = '请输入单个汉字');
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const AppSheetHeader(title: '选择车牌首字'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final prefix in kPlateProvincePrefixes)
                    ChoiceChip(
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                      label: Text(prefix),
                      selected: widget.currentPrefix == prefix,
                      onSelected: (_) => Navigator.of(context).pop(prefix),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _customController,
                      decoration: InputDecoration(
                        labelText: '自定义首字',
                        hintText: '输入单个汉字',
                        errorText: _customError,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onChanged: (_) {
                        if (_customError != null) {
                          setState(() => _customError = null);
                        }
                      },
                      onSubmitted: (_) => _confirmCustom(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(72, 56),
                    ),
                    onPressed: _confirmCustom,
                    child: const Text('确认'),
                  ),
                ],
              ),
            ),
            if (!kPlateProvincePrefixes.contains(widget.currentPrefix))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  '当前：${widget.currentPrefix}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _FeedbackCard extends StatelessWidget {
  const _FeedbackCard({required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final background =
        isError
            ? theme.colorScheme.errorContainer
            : theme.colorScheme.secondaryContainer;
    final foreground =
        isError
            ? theme.colorScheme.onErrorContainer
            : theme.colorScheme.onSecondaryContainer;
    return Semantics(
      liveRegion: true,
      child: Card(
        elevation: 0,
        color: background,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(
                isError ? Icons.error_outline : Icons.check_circle_outline,
                color: foreground,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(color: foreground),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QueryResultCard extends StatelessWidget {
  const _QueryResultCard({required this.result, required this.config});

  final PlateQueryResult result;
  final PlateConfig config;

  String _formatDate(DateTime date) {
    final now = east8Now();
    if (date.year == now.year) {
      return '最近一次 ${date.month} 月 ${date.day} 日';
    }
    return '最近一次 ${date.year} 年 ${date.month} 月 ${date.day} 日';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasRecords = result.count > 0;
    final background =
        hasRecords
            ? theme.colorScheme.secondaryContainer
            : theme.colorScheme.surfaceContainerHighest;
    final foreground =
        hasRecords
            ? theme.colorScheme.onSecondaryContainer
            : theme.colorScheme.onSurface;
    final campusBreakdown = result.byCampus.entries
        .map((entry) => '${config.campusName(entry.key)} ${entry.value} 次')
        .join('、');

    return Semantics(
      liveRegion: true,
      child: Card(
        elevation: 0,
        color: background,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                hasRecords
                    ? '近 ${result.queryDays} 天累计 ${result.count} 次'
                    : '近 ${result.queryDays} 天暂无登记记录',
                style: theme.textTheme.titleMedium?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (result.lastAtEast8 != null) ...[
                const SizedBox(height: 6),
                Text(
                  _formatDate(result.lastAtEast8!),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: foreground,
                  ),
                ),
              ],
              if (campusBreakdown.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  campusBreakdown,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: foreground,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
