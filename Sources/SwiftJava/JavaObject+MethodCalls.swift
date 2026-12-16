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

/// Produce the mangling for a method with the given argument and result types.
private func methodMangling<each Param: JavaValue>(
  parameterTypes: repeat (each Param).Type,
  resultType: JavaType
) -> String {
  var parameterTypesArray: [JavaType] = []
  for parameterType in repeat each parameterTypes {
    parameterTypesArray.append(parameterType.javaType)
  }
  return MethodSignature(
    resultType: resultType,
    parameterTypes: parameterTypesArray
  ).mangledName
}

/// Determine the number of arguments in the given parameter pack.
private func countArgs<each Arg>(_ arg: repeat each Arg) -> Int {
  var count = 0
  for _ in repeat each arg {
    count += 1
  }
  return count
}

/// Create an array of jvalue instances from the provided Java-compatible values.
private func getJValues<each Arg: JavaValue>(_ arg: repeat each Arg, in environment: JNIEnvironment) -> [jvalue] {
  .init(unsafeUninitializedCapacity: countArgs(repeat each arg)) { (buffer, initializedCount) in
    for arg in repeat each arg {
      buffer[initializedCount] = arg.getJValue(in: environment)
      initializedCount += 1
    }
  }
}

/// The method name for a Java constructor.
private let javaConstructorName = "<init>"

extension AnyJavaObject {
  /// Lookup a Java instance method on the given class given a fixed result type mangling.
  static func javaMethodLookup<each Param: JavaValue>(
    thisClass: jclass,
    methodName: String,
    parameterTypes: repeat (each Param).Type,
    resultType: JavaType,
    in environment: JNIEnvironment
  ) throws -> jmethodID {
    // Compute the method signature.
    let methodSignature = methodMangling(
      parameterTypes: repeat (each Param).self,
      resultType: resultType
    )

    // Look up the method within the class.
    return try environment.translatingJNIExceptions {
      environment.interface.GetMethodID(
        environment,
        thisClass,
        methodName,
        methodSignature
      )
    }!
  }

  /// Lookup a Java instance method on the given class.
  static func javaMethodLookup<each Param: JavaValue, Result: JavaValue>(
    thisClass: jclass,
    methodName: String,
    parameterTypes: repeat (each Param).Type,
    resultType: Result.Type,
    in environment: JNIEnvironment
  ) throws -> jmethodID {
    try environment.translatingJNIExceptions {
      try javaMethodLookup(
        thisClass: thisClass,
        methodName: methodName,
        parameterTypes: repeat each parameterTypes,
        resultType: Result.javaType,
        in: environment
      )
    }
  }

  /// Lookup a Java instance method on this instance.
  func javaMethodLookup<each Param: JavaValue, Result: JavaValue>(
    methodName: String,
    parameterTypes: repeat (each Param).Type,
    resultType: Result.Type
  ) throws -> jmethodID {
    // Retrieve the Java class instance from the object.
    let environment = try JavaVirtualMachine.shared().environment()

    let thisClass = try environment.translatingJNIExceptions {
      environment.interface.GetObjectClass(environment, javaThis)
    }!
    defer { environment.interface.DeleteLocalRef(environment, thisClass) }

    return try environment.translatingJNIExceptions {
      try Self.javaMethodLookup(
        thisClass: thisClass,
        methodName: methodName,
        parameterTypes: repeat each parameterTypes,
        resultType: Result.javaType,
        in: environment
      )
    }
  }

  /// Lookup a void-returnning Java instance method on this instance.
  func javaMethodLookup<each Param: JavaValue>(
    methodName: String,
    parameterTypes: repeat (each Param).Type
  ) throws -> jmethodID {
    // Retrieve the Java class instance from the object.
    let environment = try JavaVirtualMachine.shared().environment()

    let thisClass = try environment.translatingJNIExceptions {
      environment.interface.GetObjectClass(environment, javaThis)
    }!
    defer { environment.interface.DeleteLocalRef(environment, thisClass) }

    return try environment.translatingJNIExceptions {
      try Self.javaMethodLookup(
        thisClass: thisClass,
        methodName: methodName,
        parameterTypes: repeat each parameterTypes,
        resultType: .void,
        in: environment
      )
    }
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that produces the given result type.
  static func javaMethodCall<each Param: JavaValue, Result: JavaValue>(
    in environment: JNIEnvironment,
    this: jobject,
    method: jmethodID,
    args: repeat each Param
  ) throws -> Result {
    // Wrap arg creation, the call, and result conversion in a local frame so
    // that jstring/jarray local refs created by getJValues are freed on exit.
    let jniMethod = Result.jniMethodCall(in: environment)
    return try environment.withLocalFrame(capacity: countArgs(repeat each args) + 1) {
      let jniArgs = getJValues(repeat each args, in: environment)
      let jniResult = try environment.translatingJNIExceptions {
        jniMethod(environment, this, method, jniArgs)
      }
      return Result(fromJNI: jniResult, in: environment)
    }
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that produces the given result type.
  func javaMethodCall<each Param: JavaValue, Result: JavaValue>(
    method: jmethodID,
    args: repeat each Param
  ) throws -> Result {
    let environment = try JavaVirtualMachine.shared().environment()

    return try Self.javaMethodCall(
      in: environment,
      this: javaThis,
      method: method,
      args: repeat each args
    )
  }

  /// Look up a Java instance method on this object's class through
  /// `_JNIMemberCache`.
  ///
  /// A cached ID is reused when this object is an instance of the class the ID
  /// was resolved on (`IsInstanceOf`); calls through it dispatch virtually, so
  /// an override in this object's class is still the one that runs. Otherwise
  /// the method is resolved on this object's runtime class, as before the
  /// cache, and that class is added.
  ///
  /// 經由 `_JNIMemberCache` 在此物件的類別上查找 Java 實例方法。此物件是解析該 ID 所用類別的實例時
  /// (`IsInstanceOf`)沿用快取的 ID;經由它的呼叫是虛擬分派，所以此物件類別中的覆寫仍會被執行。否則就像
  /// 快取之前一樣在此物件的執行期類別上解析，並加入該類別。
  func cachedJavaMethodLookup<each Param: JavaValue>(
    methodName: String,
    parameterTypes: repeat (each Param).Type,
    resultKey: Any.Type,
    resultType: JavaType,
    in environment: JNIEnvironment
  ) throws -> jmethodID {
    let this = javaThis
    let key = _JNIMemberKey(
      kind: .instanceMethod,
      name: methodName,
      types: _jniMethodTypeKey(repeat (each Param).self, result: resultKey)
    )
    if let methodID = _JNIMemberCache.shared.methodID(
      for: key,
      where: { environment.interface.IsInstanceOf(environment, this, $0) == JNI_TRUE }
    ) {
      return methodID
    }

    let thisClass = try environment.translatingJNIExceptions {
      environment.interface.GetObjectClass(environment, this)
    }!
    defer { environment.interface.DeleteLocalRef(environment, thisClass) }

    let methodID = try Self.javaMethodLookup(
      thisClass: thisClass,
      methodName: methodName,
      parameterTypes: repeat (each Param).self,
      resultType: resultType,
      in: environment
    )
    _JNIMemberCache.shared.storeMethodID(methodID, for: key, resolvedOn: thisClass, in: environment)
    return methodID
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that produces the given result type.
  public func dynamicJavaMethodCall<each Param: JavaValue, Result: JavaValue>(
    methodName: String,
    arguments: repeat each Param,
    resultType: Result.Type
  ) throws -> Result {
    let environment = try JavaVirtualMachine.shared().environment()
    let methodID = try cachedJavaMethodLookup(
      methodName: methodName,
      parameterTypes: repeat (each Param).self,
      resultKey: Result.self,
      resultType: Result.javaType,
      in: environment
    )
    return try Self.javaMethodCall(
      in: environment,
      this: javaThis,
      method: methodID,
      args: repeat each arguments
    )
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that produces the given result type.
  public func dynamicJavaMethodCall<each Param: JavaValue>(
    methodName: String,
    arguments: repeat each Param
  ) throws {
    let environment = try JavaVirtualMachine.shared().environment()
    let methodID = try cachedJavaMethodLookup(
      methodName: methodName,
      parameterTypes: repeat (each Param).self,
      resultKey: Void.self,
      resultType: .void,
      in: environment
    )
    return try Self.javaMethodCall(
      in: environment,
      this: javaThis,
      method: methodID,
      args: repeat each arguments
    )
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that returns void..
  static func javaMethodCall<each Param: JavaValue>(
    in environment: JNIEnvironment,
    this: jobject,
    method: jmethodID,
    args: repeat each Param
  ) throws {
    // Wrap arg creation and the call in a local frame so that jstring/jarray
    // local refs created by getJValues are freed on exit.
    let jniMethod = environment.interface.CallVoidMethodA!
    try environment.withLocalFrame(capacity: countArgs(repeat each args) + 1) {
      let jniArgs = getJValues(repeat each args, in: environment)
      try environment.translatingJNIExceptions {
        jniMethod(environment, this, method, jniArgs)
      }
    }
  }

  /// Call a Java method with the given name and arguments, which must be of the correct
  /// type, that returns void..
  func javaMethodCall<each Param: JavaValue>(
    method: jmethodID,
    args: repeat each Param
  ) throws {
    let environment = try JavaVirtualMachine.shared().environment()

    try Self.javaMethodCall(
      in: environment,
      this: javaThis,
      method: method,
      args: repeat each args
    )
  }

  /// Construct a new Java object with the given name and arguments and return
  /// the result Java instance.
  public static func dynamicJavaNewObject<each Param: JavaValue>(
    in environment: JNIEnvironment,
    arguments: repeat each Param
  ) throws -> Self {
    let this = try dynamicJavaNewObjectInstance(in: environment, arguments: repeat each arguments)
    return Self(javaThis: this, environment: environment)
  }

  /// Construct a new Java object with the given name and arguments and return
  /// the result Java instance.
  public static func dynamicJavaNewObjectInstance<each Param: JavaValue>(
    in environment: JNIEnvironment,
    arguments: repeat each Param
  ) throws -> jobject {
    try Self.withJNIClass(in: environment) { thisClass in
      // Look the constructor up through the cache, keyed by the parameter types
      // and matched to this exact class (`IsSameObject`); on a miss, compute the
      // method signature and look it up within the class.
      // 經由快取查找建構子：以參數型別為鍵，並比對到這個確切的類別(`IsSameObject`);未命中時才算出簽章，
      // 在類別內查找。
      let key = _JNIMemberKey(
        kind: .constructor,
        name: javaConstructorName,
        types: _jniMethodTypeKey(repeat (each Param).self, result: Void.self)
      )
      let methodID: jmethodID
      if let cached = _JNIMemberCache.shared.methodID(
        for: key,
        where: { environment.interface.IsSameObject(environment, thisClass, $0) == JNI_TRUE }
      ) {
        methodID = cached
      } else {
        methodID = try Self.javaMethodLookup(
          thisClass: thisClass,
          methodName: javaConstructorName,
          parameterTypes: repeat (each Param).self,
          resultType: .void,
          in: environment
        )
        _JNIMemberCache.shared.storeMethodID(methodID, for: key, resolvedOn: thisClass, in: environment)
      }

      // Wrap arg creation and the constructor call in a local frame, promoting
      // the new object's local ref to the outer frame so the caller can wrap
      // it in a JavaObjectHolder (which will then delete that promoted ref).
      return try environment.withLocalFramePromotingResult(
        capacity: countArgs(repeat each arguments) + 1
      ) {
        let jniArgs = getJValues(repeat each arguments, in: environment)
        return try environment.translatingJNIExceptions {
          environment.interface.NewObjectA!(environment, thisClass, methodID, jniArgs)
        }!
      }!
    }
  }

  /// Retrieve the JNI field ID for a field with the given name and type,
  /// through `_JNIMemberCache` (reused when this object is an instance of the
  /// class the ID was resolved on, as for methods).
  /// 經由 `_JNIMemberCache` 取得欄位的 JNI field ID(與方法相同，此物件是解析該 ID 所用類別的實例時沿用)。
  private func getJNIFieldID<FieldType: JavaValue>(_ fieldName: String, fieldType: FieldType.Type) -> jfieldID?
  where FieldType: ~Copyable {
    let this = javaThis
    let environment = try! JavaVirtualMachine.shared().environment()

    let mangling = FieldType.jniMangling
    let key = _JNIMemberKey(kind: .instanceField, name: fieldName, signature: mangling)
    if let fieldID = _JNIMemberCache.shared.fieldID(
      for: key,
      where: { environment.interface.IsInstanceOf(environment, this, $0) == JNI_TRUE }
    ) {
      return fieldID
    }

    // Retrieve the Java class instance from the object.
    let thisClass = environment.interface.GetObjectClass(environment, this)!
    defer { environment.interface.DeleteLocalRef(environment, thisClass) }

    guard let fieldID = environment.interface.GetFieldID(environment, thisClass, fieldName, mangling) else {
      return nil
    }
    _JNIMemberCache.shared.storeFieldID(fieldID, for: key, resolvedOn: thisClass, in: environment)
    return fieldID
  }

  public subscript<FieldType: JavaValue>(
    javaFieldName fieldName: String,
    fieldType fieldType: FieldType.Type
  ) -> FieldType where FieldType: ~Copyable {
    get {
      let environment = try! JavaVirtualMachine.shared().environment()

      let fieldID = getJNIFieldID(fieldName, fieldType: fieldType)!
      let jniMethod = FieldType.jniFieldGet(in: environment)
      return FieldType(fromJNI: jniMethod(environment, javaThis, fieldID), in: environment)
    }

    nonmutating set {
      let environment = try! JavaVirtualMachine.shared().environment()

      let fieldID = getJNIFieldID(fieldName, fieldType: fieldType)!
      let jniMethod = FieldType.jniFieldSet(in: environment)
      try! environment.withLocalFrame(capacity: 1) {
        jniMethod(environment, javaThis, fieldID, newValue.getJNIValue(in: environment))
      }
    }
  }
}

extension JavaClass {
  /// Look up a static method of this class through `_JNIMemberCache`, matched
  /// to this exact class (`IsSameObject`); on a miss, compute the method
  /// signature and look the method up within the class.
  /// 經由 `_JNIMemberCache` 查找此類別的 static 方法，比對到這個確切的類別(`IsSameObject`);未命中時才算出
  /// 簽章，在類別內查找。
  func cachedStaticMethodLookup<each Param: JavaValue>(
    methodName: String,
    parameterTypes: repeat (each Param).Type,
    resultKey: Any.Type,
    resultType: JavaType,
    in environment: JNIEnvironment
  ) throws -> jmethodID {
    let thisClass = javaThis
    let key = _JNIMemberKey(
      kind: .staticMethod,
      name: methodName,
      types: _jniMethodTypeKey(repeat (each Param).self, result: resultKey)
    )
    if let methodID = _JNIMemberCache.shared.methodID(
      for: key,
      where: { environment.interface.IsSameObject(environment, thisClass, $0) == JNI_TRUE }
    ) {
      return methodID
    }

    // Compute the method signature so we can find the right method, then look up the
    // method within the class.
    let methodSignature = methodMangling(
      parameterTypes: repeat (each Param).self,
      resultType: resultType
    )
    let methodID = try environment.translatingJNIExceptions {
      environment.interface.GetStaticMethodID(
        environment,
        thisClass,
        methodName,
        methodSignature
      )
    }!
    _JNIMemberCache.shared.storeMethodID(methodID, for: key, resolvedOn: thisClass, in: environment)
    return methodID
  }

  /// Call a Java static method with the given name and arguments, which must be
  /// of the correct type, that produces the given result type.
  public func dynamicJavaStaticMethodCall<each Param: JavaValue, Result: JavaValue>(
    methodName: String,
    arguments: repeat each Param,
    resultType: Result.Type
  ) throws -> Result {
    let thisClass = javaThis
    let environment = try! JavaVirtualMachine.shared().environment()

    let methodID = try cachedStaticMethodLookup(
      methodName: methodName,
      parameterTypes: repeat (each Param).self,
      resultKey: Result.self,
      resultType: Result.javaType,
      in: environment
    )

    let jniMethod = Result.jniStaticMethodCall(in: environment)
    return try environment.withLocalFrame(capacity: countArgs(repeat each arguments) + 1) {
      let jniArgs = getJValues(repeat each arguments, in: environment)
      let jniResult = try environment.translatingJNIExceptions {
        jniMethod(environment, thisClass, methodID, jniArgs)
      }
      return Result(fromJNI: jniResult, in: environment)
    }
  }

  /// Call a Java static method with the given name and arguments, which must be
  /// of the correct type, that produces the given result type.
  public func dynamicJavaStaticMethodCall<each Param: JavaValue>(
    methodName: String,
    arguments: repeat each Param
  ) throws {
    let thisClass = javaThis
    let environment = try JavaVirtualMachine.shared().environment()

    let methodID = try cachedStaticMethodLookup(
      methodName: methodName,
      parameterTypes: repeat (each Param).self,
      resultKey: Void.self,
      resultType: .void,
      in: environment
    )

    let jniMethod = environment.interface.CallStaticVoidMethodA
    try environment.withLocalFrame(capacity: countArgs(repeat each arguments) + 1) {
      let jniArgs = getJValues(repeat each arguments, in: environment)
      try environment.translatingJNIExceptions {
        jniMethod!(environment, thisClass, methodID, jniArgs)
      }
    }
  }

  /// Retrieve the JNI field ID for a field with the given name and type.
  /// Cached through `_JNIMemberCache`, matched to this exact class (`IsSameObject`).
  /// 經由 `_JNIMemberCache` 快取，比對到這個確切的類別(`IsSameObject`)。
  private func getJNIStaticFieldID<FieldType: JavaValue>(_ fieldName: String, fieldType: FieldType.Type) -> jfieldID? {
    let environment = try! JavaVirtualMachine.shared().environment()
    let thisClass = javaThis

    let mangling = FieldType.jniMangling
    let key = _JNIMemberKey(kind: .staticField, name: fieldName, signature: mangling)
    if let fieldID = _JNIMemberCache.shared.fieldID(
      for: key,
      where: { environment.interface.IsSameObject(environment, thisClass, $0) == JNI_TRUE }
    ) {
      return fieldID
    }

    guard let fieldID = environment.interface.GetStaticFieldID(environment, thisClass, fieldName, mangling) else {
      return nil
    }
    _JNIMemberCache.shared.storeFieldID(fieldID, for: key, resolvedOn: thisClass, in: environment)
    return fieldID
  }

  public subscript<FieldType: JavaValue>(
    javaFieldName fieldName: String,
    fieldType fieldType: FieldType.Type
  ) -> FieldType {
    get {
      let environment = try! JavaVirtualMachine.shared().environment()

      let fieldID = getJNIStaticFieldID(fieldName, fieldType: fieldType)!
      let jniMethod = FieldType.jniStaticFieldGet(in: environment)
      return FieldType(fromJNI: jniMethod(environment, javaThis, fieldID), in: environment)
    }

    set {
      let environment = try! JavaVirtualMachine.shared().environment()

      let fieldID = getJNIStaticFieldID(fieldName, fieldType: fieldType)!
      let jniMethod = FieldType.jniStaticFieldSet(in: environment)
      try! environment.withLocalFrame(capacity: 1) {
        jniMethod(environment, javaThis, fieldID, newValue.getJNIValue(in: environment))
      }
    }
  }
}
