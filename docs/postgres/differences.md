# PostgreSQL 호환: 차이점 및 제한 사항

xqlite PostgreSQL 방언과 네이티브 PostgreSQL 18 간의 주요 동작 차이점, 미지원 기능 목록 및 마이그레이션 시 주의사항입니다.

---

## 1. 엔진 설계 및 동작 차이점

xqlite는 SQLite 스토리지 및 VDBE 실행 엔진을 기반으로 구현되어 있으므로, 클라이언트-서버 구조의 대형 RDBMS인 PostgreSQL과 몇 가지 구조적 차이가 있습니다.

| 영역 | PostgreSQL 18 | xqlite (PostgreSQL 방언) | 설계 이유 및 영향 |
| --- | --- | --- | --- |
| **트랜잭션 모델** | 문장 단위 자동 커밋 제어 및 MVCC 기반 다중 버전 동시성 | 기본 SQLite 트랜잭션 모델(세이브포인트, 롤백 저널/WAL) 위에서 동작 | 단일 라이터-다중 리더 모델로 동작하며, `BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT` 문법은 동일하게 지원됩니다. |
| **DDL 트랜잭션** | 스키마 변경 시 대부분 카탈로그 행 잠금으로 처리 | 트랜잭션 내에서 모든 DDL이 원자적으로 롤백 가능 (SQLite 특성 계승) | PostgreSQL과 마찬가지로 트랜잭션 내 `CREATE TABLE`, `DROP TABLE`, `ALTER TABLE` 후 `ROLLBACK` 시 완벽 복구됩니다. |
| **데이터 정렬 (Collation)** | 운영체제 로케일 기반 ICU/libc 정렬 | `NOCASE` 및 바이너리(UTF-8 바이트 순) 정렬 중심 | 일반 텍스트는 UTF-8 바이너리 순서(`memcmp`)로 정렬됩니다. 대소문자 무시 비교는 영문 ASCII 기준으로 동작합니다. |
| **바이너리 저장** | TOAST 메커니즘을 통한 대용량 튜플 외부 저장 | SQLite의 오버플로 페이지 체인 사용 | 사용자가 별도의 TOAST 설정을 신경 쓸 필요 없이 자동으로 페이지 단위로 분할 저장됩니다. |
| **UUID 저장 형식** | 16바이트 내부 바이너리 | 16바이트 `BLOB` (네트워크 바이트 순서) | `uuid_cmp()` 정렬 순서가 SQLite의 `memcmp`와 완전히 일치하여 인덱스 스캔 효율이 극대화됩니다. 질의 출력 시에는 표준 36자 문자열로 자동 변환됩니다. |
| **stable 함수** | 행마다 다시 계산 | interval의 텍스트(`::text`, `||`, `IntervalStyle`을 따르는 `xq_pg_iv_out()`)는 stable(SQLite의 `SQLITE_FUNC_SLOCHNG`)이라 상수의 텍스트는 문장에서 처음 쓸 때 한 번 만듭니다 | 같은 행에서 앞서 부른 `set_config('IntervalStyle', ...)`는 보이지만, 뒤 행의 `set_config()`가 바꾼 형식은 그 상수에 보이지 않습니다(PostgreSQL의 stable 정의는 둘 다 허용). 인덱스와 생성 열에는 여전히 쓸 수 없고 CHECK에는 쓸 수 있습니다. |
| **실수의 NaN** | `'NaN'::float8`은 NaN이고, NaN은 다른 모든 값보다 큼 | `double precision`·`real`의 NaN은 지원하지 않음: `'NaN'::float8`과 NaN을 float 열에 넣는 것은 `NaN is not supported for type double precision`(0A000) 오류입니다. NaN이 되는 계산의 결과는 SQLite처럼 NULL입니다. | SQLite의 값은 NaN이 될 수 없습니다(레코드에서 읽으면 NULL). NaN을 저장하면 sqlite3 + 확장이 읽는 인덱스의 순서가 깨집니다. `numeric`의 NaN은 지원합니다. |
| **집합 연산의 타입** | `'a' UNION SELECT 'b' UNION SELECT true`는 `UNION types text and boolean cannot be matched` | 불리언과 만난 문자열 상수는 PostgreSQL처럼 읽지만, 타입이 맞지 않는 항의 오류는 내지 않고 값을 그대로 둡니다 | |
| **통계·순서 집합 집계** | `pg_get_viewdef()`가 `WITHIN GROUP`을 보여 줌 | `variance()`·`stddev()`는 `var_samp()`·`stddev_samp()`로 보이고, `WITHIN GROUP`이 든 뷰는 SQLite 텍스트(`xq_percentile_cont(...)`)로 보입니다. 순서 집합 집계의 정렬과 `mode()`의 같음은 값의 순서(collation을 쓰지 않는 바이너리 비교)입니다. `percentile_cont(interval)`은 지원하지 않습니다. 실수 집계의 합은 arm64 빌드의 PostgreSQL처럼 `a * b + c`를 한 번에 반올림합니다(x86-64 빌드와는 마지막 자리가 다를 수 있음). 엔진 함수 `xq_float_*`, `xq_corr` ... 은 역함수가 없어 sqlite3 + 확장에서는 윈도우 함수로 쓸 수 없습니다. | |
| **커서** | 계획을 따라 행을 하나씩 만들고(holdable은 `COMMIT`에서 구체화), `SCROLL`이 없으면 계획이 뒤로 갈 수 있는지로 스크롤을 정함 | `DECLARE`가 실행될 때 질의를 끝까지 돌려 행을 메모리에 둠. `SCROLL`이 없을 때의 스크롤은 질의의 꼴로 어림함([지원 기능](features.md#23-커서)) | 커서는 언제나 insensitive이고, 큰 결과의 커서는 그만큼 메모리를 씁니다. 첫 `FETCH` 전에 질의 전체가 돕니다(부작용이 있는 함수도 그때 모두 불림). 플래너가 다른 계획을 고르면 `FETCH PRIOR`가 PostgreSQL에서만 실패하거나 그 반대일 수 있습니다. |
| **준비된 문장 (`PREPARE`)** | 계획을 한 번 세워 두고 `EXECUTE`마다 씀 | 문장의 텍스트를 두고 `EXECUTE`마다 인자를 넣은 문장을 컴파일 | 결과는 같지만 `PREPARE`가 계획 비용을 아껴 주지는 않습니다. `pg_prepared_statements` 뷰는 없습니다. |
| **`SET CONSTRAINTS`, `LOCK TABLE`** | 제약마다 미루기, 표 단위 잠금(모드 8가지) | `SET CONSTRAINTS`는 외래 키마다 미루기(같음). `LOCK`은 테이블이 든 데이터베이스 파일의 SQLite 잠금: 쓰는 모드는 `RESERVED`, 읽는 모드(`ACCESS SHARE`, `ROW SHARE`, `SHARE`)는 `SHARED` | `IMMEDIATE`가 미뤄 둔 위반을 찾을 때 PostgreSQL은 쌓인 이벤트만 보지만 xqlite는 미룬 위반의 수가 0이 아니면 그 외래 키를 테이블 전체에서 찾습니다(트랜잭션 전부터 있던 위반도 찾음). 오류는 PostgreSQL처럼 먼저 생긴 위반 중 아직 남은 것입니다. 그것을 알 수 없으면(전부터 있던 위반) 처음 찾은 행을 자식 행 쪽의 문구(`insert or update on table ...`)로 알립니다. 이 변경 전에 만든 `DEFERRABLE INITIALLY IMMEDIATE`는 `DEFERRABLE`로 남아 있지 않습니다. `LOCK`은 PostgreSQL보다 넓습니다: 같은 파일의 다른 테이블도 함께 잠기고, 쓰는 모드는 서로 다른 테이블이어도 막습니다. 반대로 `RESERVED`는 다른 연결의 읽기를 막지 않습니다(`ACCESS EXCLUSIVE`도). 기다림은 무한이 아니라 `busy_timeout`까지입니다(`55P03`). |
| **데이터 변경 `WITH`의 스냅숏** | 모든 하위 문장과 바깥 질의가 문장 시작 때의 데이터를 봄. 같은 행을 두 하위 문장이 바꾸면 어느 쪽이 될지 모름 | 하위 문장이 차례로(쓴 순서로) 돌고, 각자 앞 문장이 바꾼 데이터를 봅니다. 바깥 질의도 바뀐 데이터를 봅니다(`WITH d AS (DELETE FROM t RETURNING *) SELECT count(*) FROM t`는 지운 뒤의 수) | 하위 문장은 문장이 돌 때 연결의 방언으로 컴파일되어 차례로 실행되고(`OP_SqlExec`), 돌려준 행은 바깥 질의가 읽는 테이블 값 함수로 남습니다([내부](internals.md#6-merge와-데이터-변경-with)). |
| **`MERGE`의 실행** | 조인의 행마다 고른 동작을 바로 실행 | 조인을 먼저 다 읽어 두고, `WHEN` 절마다 그 절을 고른 행에 `UPDATE`/`DELETE`/`INSERT` 한 문장. 동작이 실행되는 순서가 절 순서입니다(제약 위반이 어느 행에서 먼저 나는지가 다를 수 있음) | 바뀐 행 수와 `RETURNING`의 행은 같고, 행의 순서는 xqlite가 조인을 읽은 순서입니다(PostgreSQL도 실행 계획에 따름). 뷰가 대상이면 뷰의 질의에 테이블의 `rowid`를 붙여 읽고, 동작은 그 뷰에 대한 `UPDATE`/`DELETE`/`INSERT`입니다([지원 기능](features.md#22-dml-데이터-조작어)). |
| **숫자 정밀도** | 임의 정밀도 BCD 십진수 연산 | IEEE 754 부동소수점 및 64비트 정수 하이브리드 연산 | 64비트 정수 범위를 넘어서는 거대 십진 연산의 경우 미세한 정밀도 차이가 발생할 수 있습니다. |

---

## 2. 미지원 기능 목록 (Unsupported)

다음 기능들은 현재 xqlite PostgreSQL 방언에서 지원되지 않습니다.

### 2.1 프로그래밍 및 절차적 언어
- **PL/pgSQL**: `CREATE FUNCTION ... AS $$ ... $$ LANGUAGE plpgsql` 형태의 절차형 함수 및 트리거 작성은 지원하지 않습니다. `DO $$ ... $$` 익명 블록도 구문 오류입니다.
- **트리거 (Triggers)**: `CREATE TRIGGER`는 지원하지 않습니다(PostgreSQL 형식도 SQLite 형식도 `CREATE TRIGGER is not supported`). 그래서 `INSTEAD OF` 트리거로 쓰는 뷰도 없습니다.
- **갱신할 수 있는 뷰**: 자동으로 갱신할 수 있는 뷰만 쓸 수 있고(`INSTEAD OF` 트리거와 `RULE`은 만들 수 없음), `ON CONFLICT DO UPDATE SET (a, b) = (SELECT ...)`는 뷰에 쓰지 못합니다. 옵션 `security_barrier`와 `security_invoker`는 저장만 하고 효과가 없습니다. 시스템 열 `ctid`를 고르는 뷰의 열은 그 이름으로 찾지 못합니다. SQLite 방언과 sqlite3에서는 이 뷰들도 쓸 수 없습니다(`cannot modify v because it is a view`).
- **`DECLARE BINARY`의 일부 타입**: 이진 커서의 `FETCH`는 와이어 서버가 이진 형식을 아는 타입만 이진으로 보내고, 나머지(`int2vector` ...)는 텍스트로 보냅니다(PostgreSQL은 모든 열이 이진).

- **`COPY`의 일부**: 서버의 파일·프로그램과 `WHERE`, `ON_ERROR ignore`, `DEFAULT`는 지원하지 않고(`0A000`), 외래 키를 줄마다 검사합니다([서버의 COPY](../server.md#copy)).

### 2.2 고급 스키마 및 관리 기능
- **`ALTER TABLE`로 바꾼 정수 기본 키**: `CREATE TABLE`에 쓴 정수 하나짜리 기본 키는 rowid이지만, `ADD PRIMARY KEY`로 더한 것은 고유 인덱스입니다. 값과 오류는 같고, 키로 찾을 때 인덱스를 한 번 더 거칩니다. 그 열의 저장 타입은 `INTEGER` 대신 `INT`로 적습니다(SQLite가 rowid로 읽지 않게). 반대로 rowid인 기본 키를 `DROP CONSTRAINT`하면 값을 행마다 열에 쓰므로 테이블 전체를 다시 쓰고, 그 열이 `UNIQUE` 제약에도 들어 있으면 지원하지 않습니다(`0A000`).
- **DDL이 받지 않는 것**: 열·테이블·뷰·시퀀스·스키마·키를 지울 때의 의존성, 다른 종류의 릴레이션에 준 `DROP`·`ALTER`, 제약의 이름과 정의의 검사는 PostgreSQL과 같습니다. 다음은 지원하지 않습니다(`0A000`): `ALTER TABLE ... RENAME CONSTRAINT`, `ALTER INDEX`·`VIEW`·`SEQUENCE ... RENAME`, 뷰의 `ALTER TABLE`(`SET DEFAULT`, `RENAME`), `ADD COLUMN`으로 더하는 생성 열과 정체성·`serial` 열. 열이 없는 테이블은 만들 수 없습니다.
- **DDL이 놓치는 것**: `ALTER COLUMN TYPE`은 그 열을 쓰는 CHECK의 연산자가 새 타입에 있는지 보지 않습니다(PostgreSQL은 `operator does not exist: text > integer`). 정의의 식에 있는 없는 함수와 연산자, 타입을 모르는 식(배열, 확장 함수 ...)의 타입도 정의할 때 거절하지 않습니다. 뷰의 질의에서 FROM에 없는 이름은 `missing FROM-clause entry for table "x"` 대신 `column "x.a" does not exist`입니다. 읽는 뷰가 여럿이면 `ALTER COLUMN TYPE`의 DETAIL은 먼저 만든 뷰를 말합니다(PostgreSQL은 카탈로그의 행 순서). 행 전체를 읽는 뷰(`SELECT t FROM t`)는 만들 때 `column "t" does not exist`로 거절합니다. `nextval()`을 부르는 뷰는 만들어지지만 읽으면 `unsafe use of xq_postgres_nextval()` 오류입니다.
- **고유 인덱스의 검사 순서**: 한 행이 고유 인덱스 둘을 어기면 PostgreSQL은 먼저 만든 인덱스의 오류를, xqlite는 SQLite처럼 나중에 만든 인덱스의 오류를 냅니다.
- **파티셔닝 (Table Partitioning)**: `PARTITION BY RANGE / LIST / HASH` 구문은 지원되지 않습니다.
- **테이블스페이스 (Tablespaces)**: `CREATE TABLESPACE` 및 물리적 디스크 경로 지정은 지원되지 않습니다 (SQLite 단일 파일 DB 특성).
- **역할 및 권한 (Roles & Privileges)**: `CREATE ROLE`, `GRANT`, `REVOKE` 문장은 구문 오류입니다. 접근 권한은 데이터베이스 파일의 권한을 따릅니다.
- **도메인 및 사용자 정의 타입 (UDT)**: `CREATE DOMAIN`과 복합·범위 타입(`CREATE TYPE ... AS (...)`, `AS RANGE`)은 지원되지 않습니다. 열거형(`CREATE TYPE ... AS ENUM`)은 지원하지만 타입은 `public`에만 두고, `ALTER TYPE ... RENAME TO`·`SET SCHEMA`는 `0A000`입니다. `=`는 인덱스를 쓰지만 `<`·`>`와 `ORDER BY`는 인덱스 없이 훑고 정렬합니다. `m < ANY (배열)`처럼 `=`·`<>`가 아닌 연산자의 `ANY`·`ALL`은 열거형에서 `0A000`입니다. `RENAME VALUE`는 뷰·CHECK·인덱스 조건·`DEFAULT`의 레이블도 바꾸지만, 그 레이블이 든 뷰가 `pg_get_viewdef()`가 PostgreSQL의 형태로 읽지 못하는 것(`WITH`, `UNION`, 서브쿼리 ...)이면 `0A000`으로 거부하고 아무것도 바꾸지 않습니다(뷰를 지우고 이름을 바꾼 뒤 다시 만듦). v0.0.6까지 만든 열거형 배열의 열에는 레이블을 검사하는 CHECK가 없습니다. v0.0.6까지 만든 뷰·CHECK·인덱스 조건에는 순서 비교가 텍스트 순서로 저장되어 있어, 다시 만들어야 레이블의 순서를 씁니다(새로 만든 것은 v0.0.6 이하가 읽지 못함).
- **`inet`·`cidr`**: 열의 인덱스는 텍스트 순서이므로 `=`와 `IN`은 인덱스를 쓰지만 `<`·`>`·`<<`와 `ORDER BY`는 인덱스 없이 훑고 정렬합니다. `i <<= ANY (배열)`처럼 포함 연산자를 `ANY`·`ALL`에 쓸 수 없습니다. 주소에 텍스트 함수나 `LIKE`를 쓰면 PostgreSQL은 오류이지만 여기서는 텍스트로 계산합니다. `WITH RECURSIVE`의 재귀 항은 열의 타입을 모르므로(다른 타입도 같음) 주소의 비교와 산술에는 캐스트가 필요합니다(`i::inet + 1`). v0.0.6까지 만든 뷰·CHECK·인덱스 조건에는 순서 비교가 텍스트 순서로 저장되어 있어, 다시 만들어야 주소의 순서를 씁니다(새로 만든 것은 v0.0.6 이하가 읽지 못함). 그때의 식 인덱스 `((t::inet))`도 다시 만들어야 쓰입니다.
- **구체화된 뷰 (Materialized Views)**: 지원하지만([지원 기능](features.md#21-ddl-데이터-정의어)) 다음이 다릅니다.
  - `REFRESH ... CONCURRENTLY`는 PostgreSQL의 조건(채워진 뷰, 조건 없는 고유 인덱스)을 검사한 뒤 보통의 `REFRESH`와 같은 일을 합니다. WAL에서는 어느 쪽이든 읽는 연결을 막지 않습니다. 모든 열이 같은 행이 둘 있어도 `21000` 오류를 내지 않습니다.
  - 쓰기를 막고 채워지지 않은 뷰의 읽기를 `55000`으로 거절하는 것은 PostgreSQL 방언뿐입니다. 다른 방언과 sqlite3에는 보통 테이블로 보이고, `WITH NO DATA`인 것은 빈 테이블입니다.
  - 채워지지 않은 뷰를 상수 조건으로 읽지 않는 질의는 `WHERE`의 `false`, 다른 정수끼리의 `1 = 0`, 그것과의 `AND`만 알아봅니다. PostgreSQL이 계획에서 빼는 다른 것(`WHERE 1 > 2`, `WHERE NOT true` ...)은 오류가 됩니다.
  - 방언 밖(sqlite3, SQLite 방언)에서 그 테이블을 지우거나 이름을 바꾸면 `xq_catalog`의 항목이 따라가지 않아 구체화된 뷰가 아니게 됩니다. 남은 질의(뷰 `xq_matview:이름`)는 보이지 않고, PostgreSQL 방언의 다음 `ALTER TABLE`이 지웁니다. 그 전에는 sqlite3의 `ALTER TABLE`이 그 뷰 때문에 실패할 수 있습니다(`DROP VIEW "xq_matview:이름"`으로 지움). `xq_matview:`로 시작하는 이름은 이 용도로 씁니다.
  - `pg_temp`에 만들 수 없고(PostgreSQL도 `TEMP`는 구문 오류), `ALTER MATERIALIZED VIEW`는 `RENAME TO`, `RENAME COLUMN`, `OWNER TO`만 됩니다(`SET SCHEMA`, `SET (...)`, `CLUSTER ON` 등은 `0A000`). `USING`, `WITH (...)`, `TABLESPACE`는 읽기만 합니다.
  - `USING`·`NATURAL` 조인의 `*`는 합쳐진 열을 맨 앞이 아니라 처음 나온 자리에 둡니다(보통 질의의 `*`와 같음). 뷰와 같은 한계로 `current_date`처럼 뷰에 쓸 수 없는 식은 쓸 수 없습니다.

### 2.3 질의 및 색인 제약
- **`LATERAL`과 뷰**: SQLite에는 `LATERAL`이 없으므로, 앞 항목의 열을 쓰는 `LATERAL` 서브쿼리는 뷰에 `json_each((SELECT xq_lateral_rows(...) FROM (서브쿼리)))`로 저장됩니다(테이블 값 함수의 인자는 앞 항목을 볼 수 있음). 서브쿼리의 행을 값의 타입과 바이트 그대로 묶고, 바깥 질의의 열은 `xq_lateral_col(b.value, i, '타입')`으로 꺼냅니다. 그래서 확장을 올린 sqlite3도 같은 결과로 읽습니다. 꺼낸 열은 함수의 결과라 SQLite의 열 친화도가 없고, 선언된 타입으로 값을 보이는 클라이언트(bytea의 `\x...`)에는 그 타입이 없습니다. `*`와 `b.*`는 만들 때의 열로 풀어 쓰고, 다른 항목의 한정되지 않은 열은 그 항목의 이름으로 한정합니다(`json_each()`의 `key`, `value`, `id` ... 열과 섞이지 않게). CTE나 열 별칭이 붙은 서브쿼리 안의 `LATERAL`, `USING`·`NATURAL` 조인과 함께 쓴 `*`는 여전히 `LATERAL in the query of a view is not supported`입니다. `RIGHT`/`FULL JOIN LATERAL`이 왼쪽 항목을 쓰면 PostgreSQL처럼 오류(`42P10`)이고, 쓰지 않으면 보통 조인입니다. 괄호 묶음 안의 `LATERAL`이 묶음 밖의 항목을 쓰는 것(`FROM a, b RIGHT JOIN LATERAL (SELECT a.x) s ON true`처럼 파서가 묶는 사슬 포함)과 묶음 안의 항목을 쓰는 것은 뷰에서 `LATERAL in the query of a view is not supported`(0A000)입니다. SQLite에서 묶음은 서브쿼리라 그 FROM이 바깥 항목을 보지 못하고, 바깥 질의의 이름은 `json_each()`가 아니라 묶음을 가리키기 때문입니다. 앞 항목을 쓰지 않는 묶음 안의 `LATERAL`은 보통 서브쿼리로 저장됩니다. 질의에서는 둘 다 됩니다.
- **`DISTINCT ON`, `GROUPING SETS`, `WITH TIES`, `INTERSECT ALL`, `LATERAL`의 모양**: 뷰에는 SQLite가 아는 모양으로 풀어 쓴 질의가 저장되고, 쓴 그대로의 질의는 그 텍스트의 주석(`/*xq_display:해시:질의*/`)에 함께 남습니다. `pg_get_viewdef()`는 그 주석의 질의를 보여 주므로 `DISTINCT ON`, `GROUPING SETS`·`ROLLUP`·`CUBE`(겹친 것, `ROLLUP ((a, b), c)` 같은 묶음 원소, `GROUP BY DISTINCT`까지 쓴 그대로), `FETCH FIRST ... WITH TIES`는 PostgreSQL과 같습니다. 다만 윈도우 함수(`OVER`)가 든 뷰는 쓴 모양이지만 PostgreSQL의 줄바꿈·괄호와 다른 한 줄입니다. `LATERAL`과 `INTERSECT ALL`/`EXCEPT ALL`은 쓴 모양이지만 PostgreSQL의 줄바꿈·한정과 다른 한 줄(`SELECT a.id, b.n FROM e AS a, LATERAL (SELECT (a.s + 1) AS n) AS b;`)입니다. `ALTER TABLE ... RENAME`이 뷰의 텍스트를 고치면 해시가 맞지 않아 주석을 버리고, 풀어 쓴 질의(`row_number() OVER (...)`의 서브쿼리, 집합마다의 `UNION ALL`, 윈도우 함수나 `DISTINCT ON`이 있으면 그 `UNION ALL`의 파생 테이블 `xq_g` 위의 질의)를 보여 줍니다. 뷰 질의의 `*`는 만들 때의 열로 풀어 씁니다(풀 수 없는 `*`, 예를 들어 함수나 `USING` 조인의 `*`는 오류). `INTERSECT ALL`/`EXCEPT ALL`의 왼쪽 항에는 `*`를 쓸 수 없고, `GROUPING SETS`의 결과 열에는 `*`를 쓸 수 없습니다(0A000). `FETCH ... WITH TIES`는 `DISTINCT`가 없는 한 `SELECT`(합성 질의가 아닌)에만 씁니다.
- **`ROWS FROM (...)`, `TABLESAMPLE`, `B'...'` 비트 문자열**: 지원하지 않습니다. `OVERLAPS`는 날짜·시각 값에만 맞게 동작하고, 정수 같은 다른 타입에 대해서도 PostgreSQL처럼 오류를 내지는 않습니다.
- **GIN / GiST / BRIN 인덱스**: SQLite B-Tree 기반 단일 인덱스 엔진을 사용하므로, GIN/GiST 특수 인덱스 문법은 B-Tree 인덱스로 대체되거나 지원되지 않습니다.
- **XML 타입 및 함수**: `xml` 데이터 타입 및 XPath/XSLT 관련 함수는 지원하지 않습니다.
- **외래 데이터 래퍼 (FDW)**: `postgres_fdw` 등의 원격 데이터베이스 연결 기능은 지원되지 않습니다.

---

## 3. 주의사항 및 권장 대응책 (Workaround)

1. **자동 증분 기본키**:
   - PostgreSQL의 `SERIAL` 또는 `BIGSERIAL`은 내부적으로 SQLite의 `AUTOINCREMENT` 및 시퀀스 카탈로그로 매핑됩니다. 새로운 테이블을 설계할 때는 표준인 `GENERATED ALWAYS AS IDENTITY` 또는 `GENERATED BY DEFAULT AS IDENTITY` 사용을 권장합니다.
2. **동적 쿼리 및 매개변수 바인딩**:
   - 질의 매개변수는 `$1`, `$2`, ... 형식의 PostgreSQL 스타일 위치 매개변수와 `?` 물음표 매개변수를 모두 지원합니다. 드라이버 사용 시 언어별 표준 바인딩 방식을 그대로 사용할 수 있습니다.
3. **대소문자 구분 규칙**:
   - 따옴표 없는 식별자는 PostgreSQL 규칙에 따라 소문자로 폴딩(folding)됩니다. 예를 들어 `SELECT MyColumn FROM MyTable`은 `SELECT mycolumn FROM mytable`로 해석됩니다. 대소문자를 유지하려면 큰따옴표(`"MyColumn"`)로 감싸야 합니다.
4. **JSON vs JSONB**:
   - JSON 연산이 빈번한 열은 인덱싱과 연산자 최적화가 적용되는 `jsonb` 타입을 사용하는 것이 성능상 훨씬 유리합니다.
