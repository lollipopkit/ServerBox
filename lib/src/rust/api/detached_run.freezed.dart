// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint, type=warning, deprecated_member_use, deprecated_member_use_from_same_package
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'detached_run.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// dart format off
T _$identity<T>(T value) => value;
/// @nodoc
mixin _$RunState {





@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is RunState);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
    return 'RunState()';
}


}

/// @nodoc
class $RunStateCopyWith<$Res>  {
$RunStateCopyWith(RunState _, $Res Function(RunState) __);
}


/// Adds pattern-matching-related methods to [RunState].
extension RunStatePatterns on RunState {
/// A variant of `map` that fallback to returning `orElse`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeMap<TResult extends Object?>({TResult Function( RunState_Running value)?  running,TResult Function( RunState_Ended value)?  ended,TResult Function( RunState_Lost value)?  lost,required TResult orElse(),}){
final _that = this;
switch (_that) {
case RunState_Running() when running != null:
return running(_that);case RunState_Ended() when ended != null:
return ended(_that);case RunState_Lost() when lost != null:
return lost(_that);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// Callbacks receives the raw object, upcasted.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case final Subclass2 value:
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult map<TResult extends Object?>({required TResult Function( RunState_Running value)  running,required TResult Function( RunState_Ended value)  ended,required TResult Function( RunState_Lost value)  lost,}){
final _that = this;
switch (_that) {
case RunState_Running():
return running(_that);case RunState_Ended():
return ended(_that);case RunState_Lost():
return lost(_that);}
}
/// A variant of `map` that fallback to returning `null`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? mapOrNull<TResult extends Object?>({TResult? Function( RunState_Running value)?  running,TResult? Function( RunState_Ended value)?  ended,TResult? Function( RunState_Lost value)?  lost,}){
final _that = this;
switch (_that) {
case RunState_Running() when running != null:
return running(_that);case RunState_Ended() when ended != null:
return ended(_that);case RunState_Lost() when lost != null:
return lost(_that);case _:
  return null;

}
}
/// A variant of `when` that fallback to an `orElse` callback.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeWhen<TResult extends Object?>({TResult Function()?  running,TResult Function( int field0)?  ended,TResult Function()?  lost,required TResult orElse(),}) {final _that = this;
switch (_that) {
case RunState_Running() when running != null:
return running();case RunState_Ended() when ended != null:
return ended(_that.field0);case RunState_Lost() when lost != null:
return lost();case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// As opposed to `map`, this offers destructuring.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case Subclass2(:final field2):
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult when<TResult extends Object?>({required TResult Function()  running,required TResult Function( int field0)  ended,required TResult Function()  lost,}) {final _that = this;
switch (_that) {
case RunState_Running():
return running();case RunState_Ended():
return ended(_that.field0);case RunState_Lost():
return lost();}
}
/// A variant of `when` that fallback to returning `null`
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? whenOrNull<TResult extends Object?>({TResult? Function()?  running,TResult? Function( int field0)?  ended,TResult? Function()?  lost,}) {final _that = this;
switch (_that) {
case RunState_Running() when running != null:
return running();case RunState_Ended() when ended != null:
return ended(_that.field0);case RunState_Lost() when lost != null:
return lost();case _:
  return null;

}
}

}

/// @nodoc


class RunState_Running extends RunState {
  const RunState_Running(): super._();
  






@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is RunState_Running);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
    return 'RunState.running()';
}


}




/// @nodoc


class RunState_Ended extends RunState {
  const RunState_Ended(this.field0): super._();
  

 final  int field0;

/// Create a copy of RunState
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$RunState_EndedCopyWith<RunState_Ended> get copyWith => _$RunState_EndedCopyWithImpl<RunState_Ended>(this, _$identity);



@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is RunState_Ended&&(identical(other.field0, field0) || other.field0 == field0));
}


@override
int get hashCode {
    return Object.hash(runtimeType,field0);
}

@override
String toString() {
    return 'RunState.ended(field0: $field0)';
}


}

/// @nodoc
abstract mixin class $RunState_EndedCopyWith<$Res> implements $RunStateCopyWith<$Res> {
  factory $RunState_EndedCopyWith(RunState_Ended value, $Res Function(RunState_Ended) _then) = _$RunState_EndedCopyWithImpl;
@useResult
$Res call({
 int field0
});




}
/// @nodoc
class _$RunState_EndedCopyWithImpl<$Res>
    implements $RunState_EndedCopyWith<$Res> {
  _$RunState_EndedCopyWithImpl(this._self, this._then);

  final RunState_Ended _self;
  final $Res Function(RunState_Ended) _then;

/// Create a copy of RunState
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? field0 = null,}) {
  return _then(RunState_Ended(
null == field0 ? _self.field0 : field0 // ignore: cast_nullable_to_non_nullable
as int,
  ));
}


}

/// @nodoc


class RunState_Lost extends RunState {
  const RunState_Lost(): super._();
  






@override
bool operator ==(Object other) {
    return identical(this, other) || (other.runtimeType == runtimeType&&other is RunState_Lost);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
    return 'RunState.lost()';
}


}




// dart format on
