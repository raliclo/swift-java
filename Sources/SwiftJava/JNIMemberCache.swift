//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2024 Apple Inc. and the Swift.org project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift.org project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import SwiftJavaJNICore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(Bionic)
import Bionic
#elseif os(Windows)
import WinSDK
#endif

// Process-wide cache of JNI class references, method IDs and field IDs used by
// the dynamic call paths (`dynamicJavaMethodCall`, `dynamicJavaStaticMethodCall`,
// `dynamicJavaNewObjectInstance`, the `javaFieldName` subscripts and
// `withJNIClass`). Before this cache every call built its JNI signature string
// and ran `GetMethodID` / `GetFieldID` by name, and every constructor ran
// `FindClass` (on Android, from a thread with no Java frame, that fails for app
// classes and fell back to `ClassLoader.findClass` through a thrown exception).
//
// 行程層級的快取，保存動態呼叫路徑所用的 JNI class 參照、method ID 與 field ID。在此之前每次呼叫都要
// 組出 JNI 簽章字串並以名稱執行 `GetMethodID`/`GetFieldID`,每次建構都要 `FindClass`(在 Android 上，
// 從沒有 Java frame 的執行緒查 app 的類別會失敗，再經由丟出的例外退回 `ClassLoader.findClass`)。
//
// Correctness rules:
// - A `jmethodID` / `jfieldID` stays valid while its class is loaded. Every
//   cached ID is stored next to a *global* reference to the class it was
//   resolved on, which keeps that class from being unloaded. The global
//   references are never deleted; the cache only grows, by one entry per
//   (member, class) pair actually used.
// - IDs and global references are valid on every thread; a `JNIEnvironment`
//   is not. Nothing here stores an environment: each call passes the calling
//   thread's environment.
// - The table is guarded by a lock. No JNI call that can run Java code
//   (`GetMethodID` may initialize a class, and a static initializer may call
//   back into Swift) is made while the lock is held; only `IsSameObject` and
//   `NewGlobalRef` / `DeleteGlobalRef` are.
//
// 正確性規則：
// - `jmethodID`/`jfieldID` 在其類別仍載入時有效。每個快取的 ID 都與解析它所用類別的**全域**參照放在一起，
//   這個參照讓該類別不會被卸載。全域參照永不刪除；快取只會增長，每個實際用到的(成員，類別)組合一筆。
// - ID 與全域參照在任何執行緒都有效,`JNIEnvironment` 則否。這裡不保存任何 environment,每次呼叫都傳入
//   呼叫端執行緒的 environment。
// - 表格由鎖保護。持鎖期間不做任何可能執行 Java 程式碼的 JNI 呼叫(`GetMethodID` 可能初始化類別，而
//   static initializer 可能回呼 Swift);只做 `IsSameObject` 與 `NewGlobalRef`/`DeleteGlobalRef`。

/// A non-recursive mutual-exclusion lock that does not depend on Foundation
/// or on the Synchronization module (which needs macOS 15).
final class _JNICacheLock: @unchecked Sendable {
  #if os(Windows)
  private let srwLock: UnsafeMutablePointer<SRWLOCK>
  #else
  private let mutex: UnsafeMutablePointer<pthread_mutex_t>
  #endif

  init() {
    #if os(Windows)
    srwLock = .allocate(capacity: 1)
    InitializeSRWLock(srwLock)
    #else
    mutex = .allocate(capacity: 1)
    mutex.initialize(to: pthread_mutex_t())
    pthread_mutex_init(mutex, nil)
    #endif
  }

  deinit {
    #if os(Windows)
    srwLock.deallocate()
    #else
    pthread_mutex_destroy(mutex)
    mutex.deinitialize(count: 1)
    mutex.deallocate()
    #endif
  }

  func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
    #if os(Windows)
    AcquireSRWLockExclusive(srwLock)
    defer { ReleaseSRWLockExclusive(srwLock) }
    #else
    pthread_mutex_lock(mutex)
    defer { pthread_mutex_unlock(mutex) }
    #endif
    return try body()
  }
}

/// Identifies one member lookup independently of the class it is resolved on.
///
/// Methods are keyed by the Swift metatypes of their parameters and result:
/// the JNI signature is a pure function of those types (`JavaValue.javaType`
/// is static), so the same types always produce the same signature, and the
/// key is built without computing the signature string. Fields are keyed by
/// their JNI mangling, because a field type may be `~Copyable` and has no
/// `Any.Type` metatype to take an `ObjectIdentifier` of.
///
/// 方法以參數與回傳值的 Swift metatype 為鍵:JNI 簽章完全由這些型別決定(`JavaValue.javaType` 是 static),
/// 所以同樣的型別必然得到同樣的簽章，而組鍵時不必算出簽章字串。欄位以其 JNI mangling 為鍵，因為欄位型別可能是
/// `~Copyable`,沒有可取 `ObjectIdentifier` 的 `Any.Type` metatype。
struct _JNIMemberKey: Hashable {
  enum Kind: UInt8 {
    case instanceMethod
    case staticMethod
    case constructor
    case instanceField
    case staticField
  }

  var kind: Kind
  var name: String
  var types: [ObjectIdentifier] = []
  var signature: String = ""
}

/// Build the type part of a method key: each parameter metatype, then the result.
func _jniMethodTypeKey<each Param>(
  _ parameterTypes: repeat (each Param).Type,
  result: Any.Type
) -> [ObjectIdentifier] {
  var ids: [ObjectIdentifier] = []
  for parameterType in repeat each parameterTypes {
    ids.append(ObjectIdentifier(parameterType))
  }
  ids.append(ObjectIdentifier(result))
  return ids
}

final class _JNIMemberCache: @unchecked Sendable {
  static let shared = _JNIMemberCache()

  private struct Entry<ID> {
    /// Global reference to the class the ID was resolved on. Never deleted.
    var javaClass: jclass
    var id: ID
  }

  private let lock = _JNICacheLock()
  private var classes: [ObjectIdentifier: jclass] = [:]
  private var methods: [_JNIMemberKey: [Entry<jmethodID>]] = [:]
  private var fields: [_JNIMemberKey: [Entry<jfieldID>]] = [:]

  // MARK: Classes, by the Swift wrapper type

  func javaClass(for swiftType: ObjectIdentifier) -> jclass? {
    lock.withLock { classes[swiftType] }
  }

  /// Store a global class reference that the caller created. If another thread
  /// stored one first, the caller's reference is deleted and the stored one is
  /// returned, so exactly one global reference per Swift type is kept.
  func storeJavaClass(
    _ globalClass: jclass,
    for swiftType: ObjectIdentifier,
    in environment: JNIEnvironment
  ) -> jclass {
    let (winner, duplicate): (jclass, Bool) = lock.withLock {
      if let existing = classes[swiftType] {
        return (existing, true)
      }
      classes[swiftType] = globalClass
      return (globalClass, false)
    }
    if duplicate {
      environment.interface.DeleteGlobalRef(environment, globalClass)
    }
    return winner
  }

  // MARK: Method and field IDs

  /// Return a cached method ID for `key` whose class satisfies `matches`.
  /// `matches` runs outside the lock, on a snapshot of the entries.
  func methodID(for key: _JNIMemberKey, where matches: (jclass) -> Bool) -> jmethodID? {
    let entries = lock.withLock { methods[key] }
    guard let entries else { return nil }
    for entry in entries where matches(entry.javaClass) {
      return entry.id
    }
    return nil
  }

  /// Remember `id` as resolved on `localClass` (any reference; a new global
  /// reference is taken here).
  func storeMethodID(
    _ id: jmethodID,
    for key: _JNIMemberKey,
    resolvedOn localClass: jclass,
    in environment: JNIEnvironment
  ) {
    store(id, for: key, resolvedOn: localClass, in: environment, table: \.methods)
  }

  func fieldID(for key: _JNIMemberKey, where matches: (jclass) -> Bool) -> jfieldID? {
    let entries = lock.withLock { fields[key] }
    guard let entries else { return nil }
    for entry in entries where matches(entry.javaClass) {
      return entry.id
    }
    return nil
  }

  func storeFieldID(
    _ id: jfieldID,
    for key: _JNIMemberKey,
    resolvedOn localClass: jclass,
    in environment: JNIEnvironment
  ) {
    store(id, for: key, resolvedOn: localClass, in: environment, table: \.fields)
  }

  private func store<ID>(
    _ id: ID,
    for key: _JNIMemberKey,
    resolvedOn localClass: jclass,
    in environment: JNIEnvironment,
    table: ReferenceWritableKeyPath<_JNIMemberCache, [_JNIMemberKey: [Entry<ID>]]>
  ) {
    guard let globalClass = environment.interface.NewGlobalRef(environment, localClass) else {
      // Out of global references: skip caching; the caller still has a valid ID.
      // 全域參照用盡：不快取；呼叫端手上的 ID 仍然有效。
      return
    }
    let duplicate: Bool = lock.withLock {
      var entries = self[keyPath: table][key] ?? []
      // Another thread may have stored the same class meanwhile.
      // 其他執行緒可能已同時存入同一個類別。
      for entry in entries
      where environment.interface.IsSameObject(environment, entry.javaClass, globalClass) == JNI_TRUE {
        return true
      }
      entries.append(Entry(javaClass: globalClass, id: id))
      self[keyPath: table][key] = entries
      return false
    }
    if duplicate {
      environment.interface.DeleteGlobalRef(environment, globalClass)
    }
  }
}
