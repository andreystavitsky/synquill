import 'package:synquill/synquill.dart';
import 'package:test/test.dart';

class _RestItem extends SynquillDataModel<_RestItem> {
  @override
  final String id;
  final String name;

  _RestItem({required this.id, required this.name});

  @override
  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  @override
  _RestItem fromJson(Map<String, dynamic> json) =>
      _RestItem(id: json['id'] as String, name: json['name'] as String);
}

class _TestRestAdapter extends BasicApiAdapter<_RestItem> {
  @override
  Uri get baseUrl => Uri.parse('https://api.example.com/v1/');

  @override
  _RestItem fromJson(Map<String, dynamic> json) =>
      _RestItem(id: json['id'] as String, name: json['name'] as String);

  @override
  Map<String, dynamic> toJson(_RestItem model) => model.toJson();

  Dio get exposedDio => dio;

  _RestItem? callParseFindOne(dynamic data, Response response) =>
      parseFindOneResponse(data, response);

  List<_RestItem> callParseFindAll(dynamic data, Response response) =>
      parseFindAllResponse(data, response);
}

class _CountingDioAdapter implements HttpClientAdapter {
  int requestCount = 0;
  bool closed = false;

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    return ResponseBody.fromString('[]', 200);
  }
}

void main() {
  group('PR5a REST adapter hardening', () {
    late _TestRestAdapter adapter;

    setUp(() {
      adapter = _TestRestAdapter();
    });

    tearDown(() {
      adapter.dispose();
    });

    test('encodes special characters in IDs via Uri.encodeComponent', () async {
      const weirdId = 'a/b?c#d&e=1';
      final encoded = Uri.encodeComponent(weirdId);

      expect(
        (await adapter.urlForFindOne(weirdId)).toString(),
        endsWith('/$encoded'),
      );
      expect(
        (await adapter.urlForUpdate(weirdId)).toString(),
        endsWith('/$encoded'),
      );
      expect(
        (await adapter.urlForReplace(weirdId)).toString(),
        endsWith('/$encoded'),
      );
      expect(
        (await adapter.urlForDelete(weirdId)).toString(),
        endsWith('/$encoded'),
      );
    });

    test('queryParamsToHttpParams normalizes nulls, drops notInList([]), '
        'and rejects duplicate (field, operator)', () {
      const nameField = FieldSelector<String?>('name', String);

      final params = adapter.queryParamsToHttpParams(
        QueryParams(filters: [
          nameField.equals(null),
          nameField.notInList([]),
        ]),
      );
      expect(params, equals({'filter[name][isNull]': ''}));

      expect(
        () => adapter.queryParamsToHttpParams(
          QueryParams(filters: [
            nameField.equals('a'),
            nameField.equals('b'),
          ]),
        ),
        throwsArgumentError,
      );

      expect(
        () => adapter.queryParamsToHttpParams(
          QueryParams(filters: [nameField.contains(null)]),
        ),
        throwsArgumentError,
      );
    });

    test('findAll and findOne short-circuit inList([]) without HTTP calls',
        () async {
      final countingAdapter = _CountingDioAdapter();
      final externalDio = Dio()..httpClientAdapter = countingAdapter;
      SynquillStorage.setConfigForTesting(
        SynquillStorageConfig(dio: externalDio),
      );
      addTearDown(() async => SynquillStorage.close());

      const idField = FieldSelector<String>('id', String);
      final localAdapter = _TestRestAdapter();

      final list = await localAdapter.findAll(
        queryParams: QueryParams(filters: [idField.inList([])]),
      );
      expect(list, isEmpty);

      final one = await localAdapter.findOne(
        '1',
        queryParams: QueryParams(filters: [idField.inList([])]),
      );
      expect(one, isNull);
      expect(countingAdapter.requestCount, equals(0));

      // Ensure external Dio is actually resolved before testing dispose().
      expect(localAdapter.exposedDio, same(externalDio));

      // dispose() must NOT close externally provided Dio.
      localAdapter.dispose();
      expect(countingAdapter.closed, isFalse);
    });

    test('dispose() closes owned Dio but not external Dio', () {
      // Owned Dio case (no external Dio configured in SynquillStorage).
      SynquillStorage.setConfigForTesting(const SynquillStorageConfig());
      addTearDown(() async => SynquillStorage.close());

      final ownedAdapter = _TestRestAdapter();
      final ownedSpy = _CountingDioAdapter();
      ownedAdapter.exposedDio.httpClientAdapter = ownedSpy;

      ownedAdapter.dispose();
      expect(ownedSpy.closed, isTrue);

      // External Dio case.
      final externalSpy = _CountingDioAdapter();
      final externalDio = Dio()..httpClientAdapter = externalSpy;
      SynquillStorage.setConfigForTesting(
        SynquillStorageConfig(dio: externalDio),
      );

      final externalAdapter = _TestRestAdapter();
      expect(externalAdapter.exposedDio, same(externalDio));

      externalAdapter.dispose();
      expect(externalSpy.closed, isFalse);
    });

    test('mapDioExceptionToSynquillStorageException maps 422 and non-string '
        '400 validation errors safely', () {
      final opts = RequestOptions(path: '/items');

      final err422 = DioException(
        requestOptions: opts,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: opts,
          statusCode: 422,
          data: {
            'errors': {
              'age': [123, true],
            },
          },
        ),
      );
      final mapped422 = mapDioExceptionToSynquillStorageException(err422);
      expect(mapped422, isA<ValidationException>());
      expect(
        (mapped422 as ValidationException).fieldErrors,
        equals({'age': ['123', 'true']}),
      );

      final err400 = DioException(
        requestOptions: opts,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: opts,
          statusCode: 400,
          data: {
            'validation_errors': {
              'code': [404, {'nested': 1}],
            },
          },
        ),
      );
      final mapped400 = mapDioExceptionToSynquillStorageException(err400);
      expect(mapped400, isA<ValidationException>());
      expect(
        (mapped400 as ValidationException).fieldErrors!['code'],
        equals(['404', '{nested: 1}']),
      );
    });

    test('response parsing handles 204 empty string and validates list items',
        () {
      final opts = RequestOptions(path: '/items');
      final resp204 = Response(
        requestOptions: opts,
        statusCode: 204,
        data: '',
      );

      expect(adapter.callParseFindOne('', resp204), isNull);
      expect(adapter.callParseFindAll('', resp204), isEmpty);

      final badListResp = Response(
        requestOptions: opts,
        statusCode: 200,
        data: ['not-a-map'],
      );
      expect(
        () => adapter.callParseFindAll(['not-a-map'], badListResp),
        throwsA(isA<ApiException>()),
      );
    });
  });
}
