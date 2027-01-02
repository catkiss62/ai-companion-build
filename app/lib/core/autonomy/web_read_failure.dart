/// Provider/read failures are not semantic judgements about a public page.
/// Codes are safe to persist; raw HTTP responses and exceptions never are.
abstract final class WebReadFailure {
  // Earlier versions saved these fallback rows as history_only.
  static bool missingAppraisal(String code) => failedRead(code) ||
      code == 'DeepSeek 未返回这一项' || code == 'DeepSeek 语义状态无效';

  static bool retryable(String code) => const {
    'deepseek_failure','invalid_items','empty_items',
    'agnes_timeout','agnes_network','agnes_output_incomplete','agnes_response_format',
    'agnes_summary_format','agnes_merge_format','agnes_summary_failed',
    'tavily_extract_timeout','tavily_extract_network_or_parse',
  }.contains(code) || RegExp(r'^(?:agnes|tavily_extract)_http_(?:408|429|5\d\d)$').hasMatch(code);
  // No timer may retry a paid request without a known outcome, or retry
  // with credentials/credits the service already rejected.
  static bool failedRead(String code) => const {
    'deepseek_not_configured', 'deepseek_unconfirmed', 'deepseek_access_unavailable',
  }.contains(code) || retryable(code) || RegExp(
    r'^(?:agnes|tavily_extract)_(?:not_configured|http_\d{3}|invalid_response|empty)$').hasMatch(code);
}
