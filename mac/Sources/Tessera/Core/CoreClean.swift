import CTesseraCore
import Foundation

enum CoreCleanTier: UInt8, Sendable {
  case rebuildable = 1
  case confirm = 2
}
struct CoreCleanRule: Sendable {
  let id: String
  let tier: CoreCleanTier
  let category: CoreCategory
  let nameZh, nameEn, reasonZh, reasonEn: String
  let consequenceZh, consequenceEn, regenerateHowZh, regenerateHowEn: String
}
struct CoreCleanItem: Sendable {
  let nodeID: UInt32
  let ruleIndex: Int
  let allocSize: UInt64
  let minDormantDays: UInt32
  let dormantDays: UInt32
  let anchorEvidence: String?
}
struct CoreLargeFile: Sendable {
  let nodeID: UInt32
  let allocSize: UInt64
  let mtime: UInt32
}
struct CoreCleanSummary: Sendable { let skippedActiveCount, skippedActiveBytes: UInt64 }
struct CoreCleanPlan: Sendable {
  let rules: [CoreCleanRule]
  let items: [CoreCleanItem]
  let largeFiles: [CoreLargeFile]
  let summary: CoreCleanSummary
}

extension CoreTree {
  static func directoryIsSafe(_ path: String, originalPath: String, identity: FileIdentity,
    excludedPaths: [String], ruleID: String?, expectedAnchor: String?, minDormantDays: UInt32,
    nowUnix: UInt32 = UInt32(clamping: Int64(Date().timeIntervalSince1970))
  ) -> Bool {
    guard ([path, originalPath, ruleID ?? "", expectedAnchor ?? ""] + excludedPaths)
      .allSatisfy({ !$0.utf8.contains(0) }) else { return false }
    let strings = excludedPaths.map { strdup($0) }
    defer { for string in strings { free(string) } }
    guard strings.allSatisfy({ $0 != nil }) else { return false }
    let pointers = strings.map { $0.map { UnsafePointer($0) } }
    return pointers.withUnsafeBufferPointer {
      ts_clean_directory_is_safe(path, $0.baseAddress, $0.count, originalPath, ruleID ?? "supplemental",
        expectedAnchor, minDormantDays, nowUnix, UInt64(UInt32(bitPattern: identity.device)), identity.inode)
    }
  }

  func computeCleanPlan(
    nowUnix: UInt32 = UInt32(clamping: Int64(Date().timeIntervalSince1970)),
    dormantDaysOverride: UInt32? = nil, largeFileMinBytes: UInt64 = 500_000_000,
    largeFileLimit: Int = 200, excludedPaths: [String] = []
  ) -> CoreCleanPlan? {
    guard !isSynthetic, excludedPaths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) })
    else { return nil }
    let strings = excludedPaths.map { strdup($0) }
    defer { for string in strings { free(string) } }
    guard strings.allSatisfy({ $0 != nil }) else { return nil }
    let pointers: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
    let plan = pointers.withUnsafeBufferPointer { buffer in
      var options = TsCleanOptions(
        large_file_min_bytes: largeFileMinBytes, large_file_limit: max(0, largeFileLimit),
        excluded_paths: buffer.baseAddress, excluded_count: buffer.count, now_unix: nowUnix,
        dormant_days_override: dormantDaysOverride ?? .max)
      return withHandle { ts_clean_plan_compute($0, &options) }
    }
    guard let plan else { return nil }
    defer { ts_clean_plan_free(plan) }
    var rules: [CoreCleanRule] = []
    for i in 0..<ts_clean_plan_rule_count(plan) {
      var raw = TsCleanRule()
      guard ts_clean_plan_rule(plan, i, &raw), let tier = CoreCleanTier(rawValue: raw.tier) else {
        return nil
      }
      rules.append(
        .init(
          id: raw.id.string ?? "", tier: tier,
          category: CoreCategory(rawValue: raw.category) ?? .other,
          nameZh: raw.name_zh.string ?? "", nameEn: raw.name_en.string ?? "",
          reasonZh: raw.reason_zh.string ?? "", reasonEn: raw.reason_en.string ?? "",
          consequenceZh: raw.consequence_zh.string ?? "",
          consequenceEn: raw.consequence_en.string ?? "",
          regenerateHowZh: raw.regenerate_how_zh.string ?? "",
          regenerateHowEn: raw.regenerate_how_en.string ?? ""))
    }
    var items: [CoreCleanItem] = []
    for i in 0..<ts_clean_plan_item_count(plan) {
      var raw = TsCleanItem()
      guard ts_clean_plan_item(plan, i, &raw), rules.indices.contains(raw.rule_index) else {
        return nil
      }
      items.append(
        .init(
          nodeID: raw.node_id, ruleIndex: raw.rule_index, allocSize: raw.alloc_size,
          minDormantDays: raw.min_dormant_days, dormantDays: raw.dormant_days, anchorEvidence: raw.anchor.string))
    }
    var files: [CoreLargeFile] = []
    for i in 0..<ts_clean_plan_large_file_count(plan) {
      var raw = TsLargeFile()
      guard ts_clean_plan_large_file(plan, i, &raw) else { return nil }
      files.append(.init(nodeID: raw.node_id, allocSize: raw.alloc_size, mtime: raw.mtime))
    }
    var summary = TsCleanSummary()
    guard ts_clean_plan_summary(plan, &summary) else { return nil }
    return .init(
      rules: rules, items: items, largeFiles: files,
      summary: .init(
        skippedActiveCount: summary.skipped_active_count,
        skippedActiveBytes: summary.skipped_active_bytes))
  }
}
