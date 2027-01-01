// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'ssh_proxy.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

SshProxy _$SshProxyFromJson(Map<String, dynamic> json) => SshProxy(
  id: json['id'] as String,
  name: json['name'] as String,
  type:
      $enumDecodeNullable(
        _$ProxyTypeEnumMap,
        json['type'],
        unknownValue: ProxyType.socks5,
      ) ??
      ProxyType.socks5,
  host: json['host'] as String,
  port: (json['port'] as num).toInt(),
  user: json['user'] as String?,
  pwd: json['pwd'] as String?,
);

Map<String, dynamic> _$SshProxyToJson(SshProxy instance) => <String, dynamic>{
  'id': instance.id,
  'name': instance.name,
  'type': _$ProxyTypeEnumMap[instance.type]!,
  'host': instance.host,
  'port': instance.port,
  'user': instance.user,
  'pwd': instance.pwd,
};

const _$ProxyTypeEnumMap = {ProxyType.socks5: 'socks5', ProxyType.http: 'http'};
