import Foundation
import Redis
import Tracing
import Vapor

/// Generic get-or-set cache over Vapor's Redis client. Falls through to calling `fetch` directly
/// (no caching) if Redis isn't configured - see `configure.swift` - so caching is an optimization,
/// not a hard dependency for local development or a degraded environment.
struct CacheService {
  let request: Request

  func getOrSet<T: Codable & Sendable>(
    _ key: String, ttlSeconds: Int, fetch: @Sendable () async throws -> T
  ) async throws -> T {
    try await withSpan("cache-get-or-set") { _ in
      guard request.application.redisConfigured else {
        return try await fetch()
      }

      if let cached = try? await request.redis.get(RedisKey(key), asJSON: T.self).get() {
        return cached
      }

      let value = try await fetch()
      try? await request.redis.setex(
        RedisKey(key), toJSON: value, expirationInSeconds: ttlSeconds
      ).get()
      return value
    }
  }

  /// The cached value for `key`, or `nil` on a miss or when Redis isn't configured.
  func get<T: Codable & Sendable>(_ key: String) async -> T? {
    guard request.application.redisConfigured else { return nil }
    return try? await request.redis.get(RedisKey(key), asJSON: T.self).get()
  }

  /// Stores `value` for `ttlSeconds`. Best-effort, like every cache write here.
  func set<T: Codable & Sendable>(_ key: String, value: T, ttlSeconds: Int) async {
    guard request.application.redisConfigured else { return }
    try? await request.redis.setex(
      RedisKey(key), toJSON: value, expirationInSeconds: ttlSeconds
    ).get()
  }

  /// Evicts one or more cache keys immediately - used after a delete/restore so the affected
  /// entity disappears from (or reappears in) browse/pickers right away, not after the normal
  /// 60s TTL (task 3.4). A no-op if Redis isn't configured, matching `getOrSet`'s own fallback.
  /// Best-effort - a delete failure just means the entry lives out its TTL, same
  /// degraded-but-not-broken behavior as a cache miss.
  func delete(_ keys: [String]) async {
    guard request.application.redisConfigured, !keys.isEmpty else { return }
    _ = try? await request.redis.delete(keys.map { RedisKey($0) }).get()
  }
}

extension Request {
  var cacheService: CacheService { CacheService(request: self) }
}

extension Application {
  private struct RedisConfiguredKey: StorageKey {
    typealias Value = Bool
  }

  var redisConfigured: Bool {
    get { storage[RedisConfiguredKey.self] ?? false }
    set { storage[RedisConfiguredKey.self] = newValue }
  }

  private struct SharedSessionRedisConfiguredKey: StorageKey {
    typealias Value = Bool
  }

  /// Whether the `.sharedSession` Redis connection (auth-web's own instance, read-only from
  /// this app) is configured - a separate flag from `redisConfigured`, which tracks this app's
  /// own cache/rate-limit Redis in `sweetrpg-catalog`. See `SessionUserAccess.swift`.
  var sharedSessionRedisConfigured: Bool {
    get { storage[SharedSessionRedisConfiguredKey.self] ?? false }
    set { storage[SharedSessionRedisConfiguredKey.self] = newValue }
  }
}
