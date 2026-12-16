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

import JavaNet
import JavaUtil
import SwiftJava
import XCTest // NOTE: Workaround for https://github.com/swiftlang/swift-java/issues/43

/// Handy reference to the JVM abstraction.
var jvm: JavaVirtualMachine {
  get throws {
    try .shared()
  }
}

class BasicRuntimeTests: XCTestCase {
  func testJavaObjectManagement() throws {
    let environment = try jvm.environment()
    let sneakyJavaThis: jobject
    do {
      let object = JavaObject(environment: environment)
      XCTAssert(object.toString().starts(with: "java.lang.Object"))

      // Make sure this object was promoted to a global reference.
      XCTAssertEqual(
        object.javaEnvironment.pointee?.pointee.GetObjectRefType(object.javaEnvironment, object.javaThis),
        JNIGlobalRefType
      )

      // Keep track of the Java object.
      sneakyJavaThis = object.javaThis
    }

    // The reference should now be invalid, because we've deleted the
    // global reference.
    XCTAssertEqual(environment.pointee?.pointee.GetObjectRefType(environment, sneakyJavaThis), JNIInvalidRefType)

    // 'super' and 'as' don't require allocating a new holder.
    let url = try URI("http://swift.org", environment: environment).toURL()!
    let superURL: JavaObject = url
    XCTAssert(url.javaHolder === superURL.javaHolder)
    let urlAgain = superURL.as(JavaURL.self)!
    XCTAssert(url.javaHolder === urlAgain.javaHolder)
  }

  func testJavaExceptionsInSwift() throws {
    let environment = try jvm.environment()

    do {
      _ = try URI("bad url", environment: environment)
    } catch {
      XCTAssertEqual(String(describing: error), "java.net.URISyntaxException: Illegal character in path at index 3: bad url")
    }
  }

  func testStaticMethods() throws {
    let environment = try jvm.environment()

    let urlConnectionClass = try JavaClass<URLConnection>(environment: environment)
    XCTAssert(urlConnectionClass.getDefaultAllowUserInteraction() == false)
  }

  func testClassInstanceLookup() throws {
    let environment = try jvm.environment()

    do {
      _ = try JavaClass<Nonexistent>(environment: environment)
    } catch {
      XCTAssertEqual(String(describing: error), "java.lang.NoClassDefFoundError: org/swift/javakit/Nonexistent")
    }
  }

  func testNullJavaStringConversion() throws {
    let environment = try jvm.environment()
    let nullString = String(fromJNI: nil, in: environment)
    XCTAssertEqual(nullString, "")
  }

  func testCrossThreadAccess() async throws {
    let environment = try jvm.environment()
    let url = try URI("https://swift.org", environment: environment).toURL()!
    let string = await Task.detached {
      // This should be called on a different thread
      url.toString()
    }.value

    XCTAssertEqual(string, "https://swift.org")
  }

  func testListIterator() throws {
    let environment = try jvm.environment()
    let integerClass = try JavaClass<JavaInteger>(environment: environment)

    let javaList = try XCTUnwrap(ArrayList<JavaInteger>(environment: environment).as(List<JavaInteger>.self))
    _ = javaList.add(integerClass.valueOf(0))
    _ = javaList.add(integerClass.valueOf(1))
    _ = javaList.add(integerClass.valueOf(2))

    XCTAssertEqual(javaList.map { $0.intValue() }, [0, 1, 2])
  }

  func testJavaOptional() throws {
    let environment = try jvm.environment()
    let integerClass = try JavaClass<JavaInteger>(environment: environment)

    let javaOptional = Optional.some(integerClass.valueOf(42)).toJavaOptional()
    if javaOptional.isPresent() {
      XCTAssertEqual(javaOptional.get().intValue(), 42)
    } else {
      XCTFail("javaOptional is empty")
    }
  }

  /// The method-ID cache must not hand one class's ID to an unrelated class
  /// with a method of the same name and signature: `size()I` here, declared
  /// separately by ArrayList, HashMap and BitSet. Alternating calls through the
  /// same static wrapper type exercise the miss, the hit, and further entries.
  /// HashMap alone does not catch a wrong reuse on HotSpot (measured
  /// 2026-12-17, JDK 21: with the class check removed it still returned 2,
  /// as `size` sits in the same vtable slot); BitSet, which extends Object
  /// directly, does.
  func testMethodIDCacheUnrelatedClassesSameSignature() throws {
    let environment = try jvm.environment()
    let integerClass = try JavaClass<JavaInteger>(environment: environment)

    let list = ArrayList<JavaInteger>(environment: environment)
    _ = list.add(integerClass.valueOf(7))
    let map = HashMap<JavaInteger, JavaInteger>(environment: environment)
    _ = map.put(integerClass.valueOf(1), integerClass.valueOf(2))
    _ = map.put(integerClass.valueOf(3), integerClass.valueOf(4))

    let listObject: JavaObject = list
    let mapObject: JavaObject = map
    let bitSetObject: JavaObject = BitSet(128, environment: environment)
    for _ in 0..<3 {
      XCTAssertEqual(try listObject.dynamicJavaMethodCall(methodName: "size", resultType: Int32.self), 1)
      XCTAssertEqual(try mapObject.dynamicJavaMethodCall(methodName: "size", resultType: Int32.self), 2)
      XCTAssertEqual(try bitSetObject.dynamicJavaMethodCall(methodName: "size", resultType: Int32.self), 128)
    }
  }

  /// Cached static field and static method IDs are matched to their class.
  func testStaticMemberCache() throws {
    let environment = try jvm.environment()
    let integerClass = try JavaClass<JavaInteger>(environment: environment)
    for _ in 0..<3 {
      XCTAssertEqual(integerClass.MAX_VALUE, Int32.max)
      XCTAssertEqual(integerClass.valueOf(5).intValue(), 5)
    }
  }

  /// Many threads miss and fill the cache at once; IDs and class references
  /// are shared, each thread uses its own JNIEnv.
  func testMethodIDCacheConcurrentThreads() throws {
    let environment = try jvm.environment()
    let list = ArrayList<JavaInteger>(environment: environment)
    let integerClass = try JavaClass<JavaInteger>(environment: environment)
    _ = list.add(integerClass.valueOf(1))
    _ = list.add(integerClass.valueOf(2))

    let iterations = 16
    let results = UnsafeMutableBufferPointer<Int32>.allocate(capacity: iterations)
    defer { results.deallocate() }
    nonisolated(unsafe) let unsafeResults = results
    nonisolated(unsafe) let sharedList = list
    DispatchQueue.concurrentPerform(iterations: iterations) { index in
      let threadEnvironment = try! JavaVirtualMachine.shared().environment()
      // Constructor and class cache, from each thread.
      let local = ArrayList<JavaInteger>(environment: threadEnvironment)
      _ = local.add(try! JavaClass<JavaInteger>(environment: threadEnvironment).valueOf(Int32(index)))
      unsafeResults[index] = sharedList.size() + local.size()
    }
    XCTAssertEqual(Array(results), Array(repeating: 3, count: iterations))
  }
}

@JavaClass("org.swift.javakit.Nonexistent")
struct Nonexistent {}
