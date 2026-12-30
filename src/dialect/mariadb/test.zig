//! End-to-end tests of the MariaDB dialect, against MariaDB's documented
//! behaviour (no MariaDB server is involved).

const std = @import("std");
const testing = std.testing;
const int = @import("../../sql/sqlite_int.zig");
const main_mod = @import("../../sql/main.zig");
const Conn = @import("../../sql/sql_test.zig").Conn;

fn open(c: *Conn) !void {
    try c.open();
    main_mod.setDialect(c.db, .mariadb);
}

test "mariadb: expressions and operators" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.expectRows("SELECT 1 + 1, 'a' 'b', 7 / 2, 7 DIV 2, -7 DIV 2, 7 % 3, 7 MOD 3", "2|ab|3.5|3|-3|1|1\n");
    try c.expectRows("SELECT 1 || 0, 0 || 0, 1 && 0, !0, NOT 1, 1 XOR 1, 1 XOR 0, NULL XOR 1", "1|0|0|1|0|0|1|NULL\n");
    try c.expectRows("SELECT NULL <=> NULL, 1 <=> NULL, 1 = NULL, 5 ^ 3, 1 << 3, 6 & 3, 6 | 1, ~0 = -1", "1|0|NULL|6|8|2|7|1\n");
    // NOT is below comparison, ! above.
    try c.expectRows("SELECT NOT 1 = 2, !1 = 2", "1|0\n");
    try c.expectRows("SELECT 'abc' = 'ABC', 'abc' LIKE 'A%', BINARY 'abc' = 'ABC', 'a' = 'A' COLLATE utf8mb4_bin", "1|1|0|0\n");
    try c.expectRows("SELECT 2 BETWEEN 1 AND 3, 5 NOT BETWEEN 1 AND 3, 2 IN (1,2), 2 NOT IN (1,3), NULL IS NULL, 1 IS TRUE, 0 IS NOT FALSE", "1|1|1|1|1|1|0\n");
    try c.expectRows("SELECT CASE WHEN 1 THEN 'y' ELSE 'n' END, CASE 2 WHEN 1 THEN 'a' WHEN 2 THEN 'b' END", "y|b\n");
    try c.expectRows("SELECT TRUE, FALSE, X'41', 0x41 = X'41', b'101', 0b11", "1|0|A|1|5|3\n");
    // 64 bits with only the top one set: the minimum i64, not an overflow.
    try c.expectRows("SELECT b'1000000000000000000000000000000000000000000000000000000000000000'", "-9223372036854775808\n");
}

test "mariadb: tokenizer quirks" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE `my table` (`a``b` INT, `select` INT)");
    try c.exec("INSERT INTO `my table` VALUES (1, 2)");
    try c.expectRows("SELECT `a``b`, `select` FROM `my table`", "1|2\n");
    try c.expectColumns("SELECT `a``b` AS 'x y' FROM `my table`", "x y");
    // Strings with escapes; double quotes are strings.
    try c.expectRows("SELECT 'it\\'s', \"say \\\"hi\\\"\", 'a\\tb', 'c''d', LENGTH('\\\\')", "it's|say \"hi\"|a\tb|c'd|1\n");
    // Comments: #, -- (with a space), /* */; --1 is not a comment.
    try c.expectRows("SELECT 1 # comment\n + 1 -- another\n, 3--1 /* c */", "2|4\n");
    // Executable comments are code; version-gated ones above ours not.
    try c.expectRows("SELECT 1 /*! + 1 */ /*!999999 + 100 */ /*M!100100 + 10 */", "12\n");
    // \% and \_ stay for LIKE, whose escape character is \.
    try c.expectRows("SELECT 'a%' LIKE 'a\\%', 'ab' LIKE 'a\\%', 'a_b' LIKE 'a\\_b', 'axb' LIKE 'a\\_b'", "1|0|1|0\n");
    try c.expectRows("SELECT ? IS NULL", "1\n");
    // Character set introducers: the constant after them.
    try c.expectRows("SELECT _latin1 'x', _utf8mb4'y' 'z', _binary X'41', _binary 0x42", "x|yz|A|B\n");
}

test "mariadb: sql_mode switches" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.expectRows("SELECT @@sql_mode", "STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION\n");
    try c.expectColumns("SELECT @@sql_mode", "@@sql_mode");
    // ANSI_QUOTES: "x" is an identifier.
    try c.exec("CREATE TABLE t (a INT)");
    try c.exec("INSERT INTO t VALUES (5)");
    try c.expectRows("SELECT \"a\" FROM t", "a\n");
    try c.exec("SET sql_mode = 'ANSI_QUOTES'");
    try c.expectRows("SELECT \"a\" FROM t", "5\n");
    try c.expectError("SELECT \"nope\" FROM t", "no such column: nope");
    // PIPES_AS_CONCAT.
    try c.expectRows("SELECT 'a' || 'b'", "0\n");
    try c.exec("SET SESSION sql_mode = 'PIPES_AS_CONCAT'");
    try c.expectRows("SELECT 'a' || 'b', 'a' || NULL", "ab|NULL\n");
    // NO_BACKSLASH_ESCAPES.
    try c.exec("SET @@session.sql_mode = 'NO_BACKSLASH_ESCAPES'");
    try c.expectRows("SELECT 'a\\nb', LENGTH('\\\\')", "a\\nb|2\n");
    // ANSI is a combination; DEFAULT restores the default.
    try c.exec("SET sql_mode = 'ansi'");
    try c.expectRows("SELECT @@sql_mode", "REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ONLY_FULL_GROUP_BY,ANSI\n");
    try c.exec("SET sql_mode = DEFAULT");
    try c.expectRows("SELECT @@SESSION.sql_mode LIKE 'STRICT_TRANS_TABLES%'", "1\n");
    try c.expectError("SET sql_mode = 'NOPE'", "Variable 'sql_mode' can't be set to the value of 'NOPE'");
    try c.exec("SET sql_mode = CONCAT(@@sql_mode, ',PIPES_AS_CONCAT')");
    try c.expectRows("SELECT 'x' || 'y'", "xy\n");
    try c.expectError("SELECT @@nope", "Unknown system variable 'nope'");
    try c.exec("SET NAMES utf8mb4; SET NAMES 'utf8' COLLATE 'utf8_general_ci'; SET CHARACTER SET utf8");
}

test "mariadb: strict and lenient INSERT" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (i TINYINT, u INT UNSIGNED, s VARCHAR(5), d DECIMAL(5,2), e ENUM('a','b'), dt DATE)");
    // Strict (the default): errors.
    try c.expectError("INSERT INTO t (i) VALUES (200)", "Out of range value for column 'i' at row 1");
    try c.expectError("INSERT INTO t (u) VALUES (-1)", "Out of range value for column 'u' at row 1");
    try c.expectError("INSERT INTO t (s) VALUES ('toolong')", "Data too long for column 's' at row 1");
    try c.expectError("INSERT INTO t (i) VALUES (1), ('x')", "Incorrect integer value: 'x' for column `main`.`t`.`i` at row 2");
    try c.expectError("INSERT INTO t (e) VALUES ('c')", "Data truncated for column 'e' at row 1");
    try c.expectError("INSERT INTO t (dt) VALUES ('2024-02-30')", "Incorrect date value: '2024-02-30' for column `main`.`t`.`dt` at row 1");
    try c.expectError("INSERT INTO t (d) VALUES (1000)", "Out of range value for column 'd' at row 1");
    try c.expectRows("SELECT count(*) FROM t", "0\n");
    // Conversions that fit.
    try c.exec("INSERT INTO t VALUES ('12', '7', 'ab   ', 1.235, 'B', '20240105')");
    try c.expectRows("SELECT i, u, s, d, e, dt, typeof(i) FROM t", "12|7|ab   |1.24|b|2024-01-05|integer\n");
    // Lenient: clipped with warnings.
    try c.exec("DELETE FROM t");
    try c.exec("SET sql_mode = ''");
    try c.exec("INSERT INTO t VALUES (200, -1, 'toolong', 1000, 'c', 'garbage')");
    try c.expectRows("SHOW WARNINGS", "Warning|1264|Out of range value for column 'i' at row 1\n" ++
        "Warning|1264|Out of range value for column 'u' at row 1\n" ++
        "Warning|1265|Data truncated for column 's' at row 1\n" ++
        "Warning|1264|Out of range value for column 'd' at row 1\n" ++
        "Warning|1265|Data truncated for column 'e' at row 1\n" ++
        "Warning|1265|Data truncated for column 'dt' at row 1\n");
    try c.expectRows("SELECT @@warning_count", "6\n");
    try c.expectRows("SHOW COUNT(*) WARNINGS", "6\n");
    try c.expectRows("SELECT i, u, s, d, e, dt FROM t", "127|0|toolo|999.99||0000-00-00\n");
    try c.expectRows("SHOW WARNINGS", "");
    // INSERT IGNORE is lenient in strict mode too.
    try c.exec("SET sql_mode = DEFAULT");
    try c.exec("DELETE FROM t");
    try c.exec("INSERT IGNORE INTO t (i, s) VALUES (-500, 'abcdefg')");
    try c.expectRows("SELECT i, s FROM t", "-128|abcde\n");
    // NULL into NOT NULL, and a NOT NULL column without a default left
    // out.
    try c.exec("CREATE TABLE nn (a INT NOT NULL, b INT NOT NULL DEFAULT 5, c VARCHAR(3))");
    try c.expectError("INSERT INTO nn (a) VALUES (NULL)", "Column 'a' cannot be null");
    try c.expectError("INSERT INTO nn (c) VALUES ('x')", "Field 'a' doesn't have a default value");
    try c.exec("INSERT IGNORE INTO nn (a) VALUES (NULL)");
    try c.expectRows("SHOW WARNINGS", "Warning|1048|Column 'a' cannot be null\n");
    try c.exec("SET sql_mode = ''");
    try c.exec("INSERT INTO nn (c) VALUES ('y')");
    try c.expectRows("SHOW WARNINGS", "Warning|1364|Field 'a' doesn't have a default value\n");
    try c.expectError("INSERT INTO nn (a) VALUES (NULL)", "Column 'a' cannot be null");
    try c.exec("INSERT INTO nn (a) VALUES (1), (NULL)");
    try c.expectRows("SELECT a, b, c FROM nn", "0|5|NULL\n0|5|y\n1|5|NULL\n0|5|NULL\n");
    try c.exec("SET sql_mode = DEFAULT");
    // UPDATE converts too.
    try c.expectError("UPDATE t SET i = 1000", "Out of range value for column 'i' at row 1");
    try c.exec("UPDATE IGNORE t SET i = 1000");
    try c.expectRows("SELECT i FROM t", "127\n");
}

test "mariadb: AUTO_INCREMENT" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (id INT NOT NULL AUTO_INCREMENT, v VARCHAR(10), PRIMARY KEY (id)) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4");
    try c.exec("INSERT INTO t (v) VALUES ('a'), ('b')");
    try c.expectRows("SELECT LAST_INSERT_ID()", "2\n");
    try c.exec("INSERT INTO t VALUES (NULL, 'c'), (0, 'd')");
    try c.exec("INSERT INTO t VALUES (10, 'e')");
    try c.exec("INSERT INTO t (v) VALUES ('f')");
    try c.expectRows("SELECT id, v FROM t ORDER BY id", "1|a\n2|b\n3|c\n4|d\n10|e\n11|f\n");
    // Deleted values are not reused.
    try c.exec("DELETE FROM t WHERE id = 11");
    try c.exec("INSERT INTO t (v) VALUES ('g')");
    try c.expectRows("SELECT max(id) FROM t", "12\n");
    // NO_AUTO_VALUE_ON_ZERO: 0 is stored.
    try c.exec("SET sql_mode = 'NO_AUTO_VALUE_ON_ZERO'");
    try c.exec("INSERT INTO t VALUES (0, 'zero')");
    try c.expectRows("SELECT v FROM t WHERE id = 0", "zero\n");
    // AUTO_INCREMENT=n.
    try c.exec("CREATE TABLE u (id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, x INT) AUTO_INCREMENT=100");
    try c.exec("INSERT INTO u (x) VALUES (1)");
    try c.expectRows("SELECT id FROM u", "100\n");
    // TRUNCATE starts again.
    try c.exec("TRUNCATE TABLE u");
    try c.exec("INSERT INTO u (x) VALUES (1)");
    try c.expectRows("SELECT id FROM u", "1\n");
    try c.expectError("CREATE TABLE bad (id INT AUTO_INCREMENT, k INT, PRIMARY KEY (k))", "xqlite: an AUTO_INCREMENT column must be the PRIMARY KEY (or the only UNIQUE key of a table without one)");
    // SERIAL.
    try c.exec("CREATE TABLE s (id SERIAL, v INT)");
    try c.exec("INSERT INTO s (v) VALUES (1), (2)");
    try c.expectRows("SELECT id FROM s", "1\n2\n");
}

test "mariadb: ON DUPLICATE KEY UPDATE, REPLACE, INSERT IGNORE" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (id INT PRIMARY KEY, email VARCHAR(50) UNIQUE, n INT DEFAULT 0)");
    try c.exec("INSERT INTO t VALUES (1, 'a@x', 1)");
    try c.exec("INSERT INTO t VALUES (1, 'b@x', 5) ON DUPLICATE KEY UPDATE n = n + VALUES(n)");
    try c.expectRows("SELECT id, email, n FROM t", "1|a@x|6\n");
    // On the other unique key, case-insensitively.
    try c.exec("INSERT INTO t VALUES (2, 'A@X', 1) ON DUPLICATE KEY UPDATE n = 100");
    try c.expectRows("SELECT id, email, n FROM t", "1|a@x|100\n");
    try c.exec("REPLACE INTO t VALUES (1, 'c@x', 7)");
    try c.expectRows("SELECT id, email, n FROM t", "1|c@x|7\n");
    try c.exec("INSERT IGNORE INTO t VALUES (1, 'd@x', 8), (3, 'e@x', 9)");
    try c.expectRows("SELECT id, email, n FROM t ORDER BY id", "1|c@x|7\n3|e@x|9\n");
    try c.expectError("INSERT INTO t VALUES (4, 'C@X', 1)", "Duplicate entry 'C@X' for key 'email'");
    // INSERT ... SET, DEFAULT, RETURNING.
    try c.exec("INSERT INTO t SET id = 5, email = 'f@x'");
    try c.expectRows("INSERT INTO t VALUES (6, 'g@x', DEFAULT) RETURNING id, n", "6|0\n");
    try c.expectRows("SELECT n FROM t WHERE id = 5", "0\n");
    try c.expectError("INSERT INTO t VALUES (7)", "Column count doesn't match value count at row 1");
    try c.expectRows("DELETE FROM t WHERE id >= 5 RETURNING id", "5\n6\n");
    // INSERT ... SELECT converts.
    try c.exec("CREATE TABLE small (b TINYINT)");
    try c.expectError("INSERT INTO small SELECT n * 100 FROM t", "Out of range value for column 'b' at row 1");
    try c.exec("INSERT INTO small SELECT n FROM t WHERE id = 1");
    try c.expectRows("SELECT b FROM small", "7\n");
}

test "mariadb: SELECT forms" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a INT, b VARCHAR(10)); INSERT INTO t VALUES (1,'x'),(2,'y'),(3,'x'),(4,'z')");
    try c.expectRows("SELECT a FROM t ORDER BY a LIMIT 2", "1\n2\n");
    try c.expectRows("SELECT a FROM t ORDER BY a LIMIT 1, 2", "2\n3\n");
    try c.expectRows("SELECT a FROM t ORDER BY a LIMIT 2 OFFSET 2", "3\n4\n");
    try c.expectRows("SELECT a FROM t ORDER BY a DESC OFFSET 1 ROWS FETCH FIRST 1 ROWS ONLY", "3\n");
    try c.expectRows("SELECT b, count(*) AS n FROM t GROUP BY b HAVING n > 1", "x|2\n");
    try c.expectRows("SELECT DISTINCT b FROM t ORDER BY b", "x\ny\nz\n");
    try c.expectRows("SELECT a FROM t WHERE a < 2 UNION SELECT a FROM t WHERE a > 3 ORDER BY a DESC", "4\n1\n");
    try c.expectRows("SELECT b FROM t WHERE a = 1 UNION ALL SELECT b FROM t WHERE a = 3", "x\nx\n");
    try c.expectRows("SELECT b FROM t WHERE a = 1 UNION DISTINCT SELECT b FROM t WHERE a = 3", "x\n");
    try c.expectRows("(SELECT a FROM t ORDER BY a LIMIT 1) UNION ALL (SELECT a FROM t ORDER BY a DESC LIMIT 1)", "1\n4\n");
    try c.expectRows("SELECT x.a, y.a FROM t x JOIN t y ON y.a = x.a + 1 WHERE x.a = 1", "1|2\n");
    try c.expectRows("SELECT x.a, y.a FROM t x STRAIGHT_JOIN t y ON y.a = x.a + 1 WHERE x.a = 2", "2|3\n");
    try c.expectRows("SELECT x.a, y.a FROM t x LEFT OUTER JOIN t y ON y.a = x.a + 10 WHERE x.a = 1", "1|NULL\n");
    try c.expectRows("SELECT count(*) FROM t x, t y", "16\n");
    try c.expectRows("SELECT a FROM t WHERE a IN (SELECT a FROM t WHERE b = 'x') ORDER BY 1", "1\n3\n");
    try c.expectRows("SELECT (SELECT max(a) FROM t), EXISTS(SELECT 1 FROM t WHERE a = 9)", "4|0\n");
    try c.expectRows("WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 3) SELECT GROUP_CONCAT(n ORDER BY n DESC SEPARATOR '-') FROM r", "3-2-1\n");
    try c.expectRows("SELECT GROUP_CONCAT(DISTINCT b ORDER BY b) FROM t", "x,y,z\n");
    try c.expectRows("SELECT GROUP_CONCAT(a, b ORDER BY a) FROM t", "1x,2y,3x,4z\n");
    try c.expectRows("SELECT a, row_number() OVER (PARTITION BY b ORDER BY a) FROM t ORDER BY a", "1|1\n2|1\n3|2\n4|1\n");
    try c.expectRows("SELECT sum(a) OVER w FROM t WINDOW w AS (ORDER BY a ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY a", "1\n3\n5\n7\n");
    try c.expectRows("SELECT 1 FROM DUAL", "1\n");
    try c.expectRows("SELECT SQL_NO_CACHE a FROM t WHERE a = 1 FOR UPDATE", "1\n");
    try c.expectRows("SELECT * FROM (SELECT a FROM t) AS s WHERE s.a = 2", "2\n");
    try c.expectRows("SELECT a FROM t FORCE INDEX (PRIMARY) WHERE a = 3", "3\n");
}

test "mariadb: functions" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.expectRows("SELECT IFNULL(NULL, 2), IF(1 > 2, 'y', 'n'), CONCAT('a', 1, 'b'), CONCAT('a', NULL), CONCAT_WS('-', 'a', NULL, 'b')", "2|n|a1b|NULL|a-b\n");
    try c.expectRows("SELECT CAST('12abc' AS SIGNED), CAST(1.5 AS CHAR), CAST('3.456' AS DECIMAL(5,2)), CAST('2024-01-02 10:00:00' AS DATE)", "12|1.5|3.46|2024-01-02\n");
    try c.expectRows("SELECT LENGTH('é'), CHAR_LENGTH('é'), UCASE('a'), LCASE('B'), SUBSTRING('hello', 2, 3), SUBSTRING('hello' FROM 2), MID('hello', 2, 1)", "2|1|A|b|ell|ello|e\n");
    try c.expectRows("SELECT TRIM('  x  '), TRIM(LEADING 'x' FROM 'xxaxx'), TRIM(TRAILING FROM 'a  '), LOCATE('l', 'hello'), LOCATE('l', 'hello', 4), POSITION('l' IN 'hello')", "x|axx|a|3|4|3\n");
    try c.expectRows("SELECT LPAD('5', 3, '0'), RPAD('ab', 4, '.'), LEFT('hello', 2), RIGHT('hello', 3), REPEAT('ab', 2), REVERSE('abc'), HEX(255), HEX('A')", "005|ab..|he|llo|abab|cba|FF|41\n");
    try c.expectRows("SELECT FLOOR(1.5), CEIL(1.2), POW(2, 10), ROUND(2.5), TRUNCATE(1.29, 1), ABS(-3), GREATEST(1, 5, 3), LEAST(4, 2), MOD(10, 3)", "1|2|1024.0|3|1.2|3|5|2|1\n");
    try c.expectRows("SELECT FORMAT(1234567.891, 2), FIND_IN_SET('b', 'a,b,c'), FIELD('b', 'a', 'b'), ELT(2, 'a', 'b')", "1,234,567.89|2|2|b\n");
    try c.expectRows("SELECT DATE_ADD('2024-01-31', INTERVAL 1 MONTH), '2024-01-01' + INTERVAL 1 DAY, DATE_SUB('2024-03-01 00:00:00', INTERVAL 1 SECOND)", "2024-02-29|2024-01-02|2024-02-29 23:59:59\n");
    try c.expectRows("SELECT YEAR('2024-05-06'), MONTH('2024-05-06'), DAY('2024-05-06'), DAYOFWEEK('2024-05-06'), DATEDIFF('2024-03-01', '2024-02-01'), LAST_DAY('2023-02-10')", "2024|5|6|2|29|2023-02-28\n");
    try c.expectRows("SELECT DATE_FORMAT('2024-05-06 13:04:05', '%Y/%m/%d %H:%i:%s %W %M %D'), EXTRACT(YEAR FROM '2024-05-06')", "2024/05/06 13:04:05 Monday May 6th|2024\n");
    try c.expectRows("SELECT TIMESTAMPDIFF(MONTH, '2024-01-15', '2024-03-14'), TIMESTAMPDIFF(DAY, '2024-01-01', '2024-01-31')", "1|30\n");
    try c.expectRows("SELECT NOW() = CURRENT_TIMESTAMP, LENGTH(NOW()), LENGTH(CURDATE()), DATABASE(), VERSION() LIKE '%MariaDB%'", "1|19|10|main|1\n");
    try c.expectRows("SELECT ISNULL(NULL), COALESCE(NULL, 1), NULLIF(1, 1)", "1|1|NULL\n");
    try c.expectRows("SELECT ROUND(2.5), ROUND(2.567, 2), ROUND(-2.5), ROUND(15, -1), CAST('2024-02-30' AS DATE)", "3|2.57|-3|20|NULL\n");
    try c.expectRows("SELECT ASCII('A'), DAYNAME('2024-05-06'), MONTHNAME('2024-05-06'), TIME('2024-01-01 10:20:30'), STR_TO_DATE('01/02/2024', '%m/%d/%Y')", "65|Monday|May|10:20:30|2024-01-02\n");
    // IN compares with the default collation too.
    try c.expectRows("SELECT 'a' IN ('A', 'b'), 'a' IN ('A'), 'a' IN (SELECT 'A')", "1|1|1\n");
}

test "mariadb: JSON functions" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    // MariaDB's spacing, numbers and strings as written, several paths in
    // document order.
    try c.expectRows("SELECT JSON_EXTRACT('{\"a\":{\"b\" : 1,\"c\":[1 ,2]}}', '$.a'), JSON_EXTRACT('{\"a\":[1,2]}', '$.a[1]', '$.a'), JSON_EXTRACT('[1.50, \"\\\\u00e9\"]', '$[*]')", "{\"b\": 1, \"c\": [1, 2]}|[[1, 2], 2]|[1.50, \"\\u00e9\"]\n");
    try c.expectRows("SELECT JSON_EXTRACT('[1,2,3]', '$[last]'), JSON_EXTRACT('[1,2,3]', '$[0 to 1]'), JSON_EXTRACT('{\"a\":{\"a\":1}}', '$**.a'), JSON_EXTRACT('{\"a\":1}', '$[0].a'), JSON_EXTRACT('{\"a\":1}', 'bad')", "3|[1, 2]|[{\"a\": 1}, 1]|1|NULL\n");
    try c.expectRows("SELECT JSON_VALUE('{\"a\":\"x\\\\ny\"}', '$.a') = 'x\ny', JSON_VALUE('{\"a\":true}', '$.a'), JSON_QUERY('{\"a\":{\"b\" : 1}}', '$.a'), JSON_QUERY('{\"a\":1}', '$.a')", "1|1|{\"b\" : 1}|NULL\n");
    try c.expectRows("SELECT JSON_UNQUOTE('\"a\\\\tb\"'), JSON_UNQUOTE('[1]'), JSON_QUOTE('a\"b'), JSON_QUOTE(1)", "a\tb|[1]|\"a\\\"b\"|NULL\n");
    // JSON arguments are JSON, booleans true/false, other strings strings.
    try c.expectRows("SELECT JSON_OBJECT('a', 1, 'b', 'x', 'c', NULL, 'd', TRUE, 'e', 1 > 2, 'f', JSON_ARRAY(1, 2), 'g', '[1]')", "{\"a\": 1, \"b\": \"x\", \"c\": null, \"d\": true, \"e\": false, \"f\": [1, 2], \"g\": \"[1]\"}\n");
    try c.expectRows("SELECT JSON_ARRAY(JSON_COMPACT('{\"a\" : 1}')), JSON_ARRAY(JSON_KEYS('{\"a\":1}')), JSON_ARRAY(JSON_EXTRACT('[\"s\"]', '$[0]'))", "[{\"a\" : 1}]|[\"[\\\"a\\\"]\"]|[\"s\"]\n");
    try c.expectRows("SELECT JSON_TYPE('1.5'), JSON_TYPE('1e3'), JSON_TYPE('true'), JSON_TYPE('x'), JSON_DEPTH('{\"a\":[1,{\"b\":2}]}'), JSON_LENGTH('{\"a\":[1,2]}', '$.a'), JSON_KEYS('{\"a\":1,\"b\":2,\"a\":3}')", "DOUBLE|INTEGER|BOOLEAN|NULL|4|2|[\"a\", \"b\"]\n");
    try c.expectRows("SELECT JSON_CONTAINS('[1,[2,3]]', '2'), JSON_CONTAINS('{\"a\":1}', '1'), JSON_CONTAINS('{\"a\":1}', '1', '$.z'), JSON_CONTAINS_PATH('{\"a\":1}', 'one', '$.z', '$.a'), JSON_EXISTS('[1]', '$[0]'), JSON_OVERLAPS('[1,2]', '[2,3]')", "1|0|0|1|1|1\n");
    try c.expectRows("SELECT JSON_SET('{\"a\" : 1}', '$.a', 2, '$.b', 'x'), JSON_INSERT('[1]', '$[5]', 2), JSON_REPLACE('{\"a\":1}', '$.b', 2), JSON_SET('1', '$[1]', 2), JSON_SET('{\"a\":1}', '$.*', 5)", "{\"a\": 2, \"b\": \"x\"}|[1, 2]|{\"a\": 1}|[1, 2]|NULL\n");
    try c.expectRows("SELECT JSON_REMOVE('[1,2,3]', '$[0]', '$[0]'), JSON_ARRAY_APPEND('{\"a\":1}', '$.a', 2), JSON_ARRAY_INSERT('[1,2]', '$[0]', 0), JSON_ARRAY_APPEND('{\"a\":1}', '$.z', 2)", "[3]|{\"a\": [1, 2]}|[0, 1, 2]|NULL\n");
    try c.expectRows("SELECT JSON_MERGE('{\"a\":1}', '{\"a\":2,\"b\":3}'), JSON_MERGE_PATCH('{\"a\":1,\"b\":2}', '{\"a\":null,\"c\":3}'), JSON_MERGE_PATCH('{\"a\":1}', NULL)", "{\"a\": [1, 2], \"b\": 3}|{\"b\": 2, \"c\": 3}|NULL\n");
    try c.expectRows("SELECT JSON_SEARCH('[\"a\",\"b\",{\"c\":\"A\"}]', 'all', 'a'), JSON_SEARCH('[\"abc\"]', 'one', 'a%'), JSON_SEARCH('[\"a\"]', 'one', 'z')", "[\"$[0]\", \"$[2].c\"]|\"$[0]\"|NULL\n");
    try c.expectRows("SELECT JSON_COMPACT('{ \"a\" : [ 1 , 2 ] }'), JSON_LOOSE('{\"a\":[1,2]}'), JSON_DETAILED('[1]'), JSON_NORMALIZE('{\"b\":1,\"a\":0.10}'), JSON_EQUALS('{\"a\":1,\"b\":2}', '{\"b\":2,\"a\":1.0}')", "{\"a\":[1,2]}|{\"a\": [1, 2]}|[\n    1\n]|{\"a\":1.0E-1,\"b\":1.0E0}|1\n");
    // A comparison sees JSON_EXTRACT's string without its quotes.
    try c.expectRows("SELECT JSON_EXTRACT('{\"a\":\"b\"}', '$.a') = 'b', JSON_EXTRACT('{\"a\":2}', '$.a') = 2, JSON_EXTRACT('{\"a\":2}', '$.a') + 1", "1|1|3\n");
    try c.expectError("SELECT JSON_OBJECT('a')", "Incorrect parameter count in the call to native function 'JSON_OBJECT'");

    // A JSON column is JSON in JSON_OBJECT/JSON_ARRAY/JSON_ARRAYAGG.
    try c.exec("CREATE TABLE t (id INT, j JSON, s TEXT)");
    try c.exec("INSERT INTO t VALUES (1, '{\"k\" : 3, \"l\":[1, 2]}', '{\"x\":1}'), (2, '[]', NULL)");
    try c.expectRows("SELECT JSON_OBJECT('j', j, 's', s), JSON_ARRAY(t.j) FROM t WHERE id = 1", "{\"j\": {\"k\" : 3, \"l\":[1, 2]}, \"s\": \"{\\\"x\\\":1}\"}|[{\"k\" : 3, \"l\":[1, 2]}]\n");
    try c.expectRows("SELECT JSON_ARRAYAGG(id ORDER BY id DESC), JSON_ARRAYAGG(j), JSON_OBJECTAGG(id, s), JSON_ARRAYAGG(id LIMIT 1) FROM t", "[2,1]|[{\"k\" : 3, \"l\":[1, 2]},[]]|{\"1\":\"{\\\"x\\\":1}\", \"2\":null}|[1]\n");
    try c.expectRows("SELECT JSON_ARRAYAGG(id) FROM t WHERE id > 5", "NULL\n");
    try c.expectError("SELECT JSON_ARRAYAGG(id) OVER () FROM t", "This version of MariaDB doesn't yet support 'JSON_ARRAYAGG() aggregate as window function'");
    // MySQL's -> and ->>.
    try c.expectRows("SELECT j->'$.k', j->>'$.l[1]' FROM t WHERE id = 1", "3|2\n");

    // JSON_TABLE.
    try c.expectRows("SELECT jt.* FROM JSON_TABLE('[{\"a\":1,\"b\":\"x\"},{\"a\":2}]', '$[*]' COLUMNS (rn FOR ORDINALITY, a INT PATH '$.a', b VARCHAR(10) PATH '$.b' DEFAULT 'dflt' ON EMPTY, e INT EXISTS PATH '$.b')) AS jt", "1|1|x|1\n2|2|dflt|0\n");
    try c.expectRows("SELECT t.id, v FROM t, JSON_TABLE(t.j, '$.l[*]' COLUMNS (v INT PATH '$')) jt ORDER BY v DESC", "1|2\n1|1\n");
    try c.expectRows("SELECT t.id, jt.v FROM t LEFT JOIN JSON_TABLE(t.j, '$.l[*]' COLUMNS (v INT PATH '$')) jt ON 1 WHERE t.id = 2", "2|NULL\n");
    try c.expectRows("SELECT * FROM JSON_TABLE('[{\"a\":1,\"b\":[1,2],\"c\":[3]}]', '$[*]' COLUMNS (a INT PATH '$.a', NESTED PATH '$.b[*]' COLUMNS (b INT PATH '$'), NESTED PATH '$.c[*]' COLUMNS (c INT PATH '$', o FOR ORDINALITY))) jt", "1|1|NULL|NULL\n1|2|NULL|NULL\n1|NULL|3|1\n");
    try c.expectRows("SELECT jt.* FROM JSON_TABLE('[300, \"12abc\", 2.5, true, null, [1]]', '$[*]' COLUMNS (ti TINYINT PATH '$', v VARCHAR(2) PATH '$', j JSON PATH '$')) jt", "127|30|300\n12|12|\"12abc\"\n3|2.|2.5\n1|tr|true\nNULL|NULL|NULL\nNULL|NULL|[1]\n");
    try c.expectColumns("SELECT * FROM JSON_TABLE('[1]', '$[*]' COLUMNS (v INT PATH '$')) jt, (SELECT 2 AS w) d", "v|w");
    try c.expectError("SELECT * FROM JSON_TABLE('[{}]', '$[*]' COLUMNS (a INT PATH '$.a' ERROR ON EMPTY)) jt", "Field 'a' can't be set for JSON_TABLE 'jt'.");
    try c.expectError("SELECT * FROM JSON_TABLE('[[1]]', '$[*]' COLUMNS (a INT PATH '$' ERROR ON ERROR)) jt", "Can't store an array or an object in the scalar column 'a' of JSON_TABLE 'jt'.");
    try c.expectError("SELECT * FROM JSON_TABLE('[1]', '$[*]' COLUMNS (a INT PATH '$'))", "Every table function must have an alias.");
    try c.expectError("SELECT * FROM JSON_TABLE('x', '$[*]' COLUMNS (a INT PATH '$')) jt", "Syntax error in JSON text in argument 1 to function 'JSON_TABLE' at position 1");

    // The schema keeps the dialect's functions qualified, and the view of
    // a JSON_TABLE its lowered form.
    try c.exec("CREATE VIEW v AS SELECT id, JSON_OBJECT('j', j) AS o, jt.n FROM t, JSON_TABLE(t.j, '$.l[*]' COLUMNS (n INT PATH '$')) jt");
    try c.expectRows("SELECT o, n FROM v ORDER BY n", "{\"j\": {\"k\" : 3, \"l\":[1, 2]}}|1\n{\"j\": {\"k\" : 3, \"l\":[1, 2]}}|2\n");
    try c.expectRows("SELECT sql LIKE '%xq_mariadb_JSON_OBJECT(''j'', xq_maria_json_col(\"j\"))%\"xq_maria_json_table\"(\"t\".\"j\", ''{%' FROM sqlite_schema WHERE name = 'v'", "1\n");
    try c.exec("CREATE TABLE g (j JSON, a INT AS (JSON_VALUE(j, '$.a')) STORED, CHECK (JSON_LENGTH(j) < 3))");
    try c.exec("INSERT INTO g (j) VALUES ('{\"a\":5}')");
    try c.expectRows("SELECT a FROM g", "5\n");
    try c.expectError("INSERT INTO g (j) VALUES ('[1,2,3]')", "CONSTRAINT `CONSTRAINT_1` failed for `main`.`g`");
}

test "mariadb: collation and case-insensitive keys" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE u (name VARCHAR(20) NOT NULL, code VARCHAR(10) COLLATE utf8mb4_bin, UNIQUE KEY uk_name (name), KEY (code))");
    try c.exec("INSERT INTO u VALUES ('Alice', 'A'), ('bob', 'a')");
    try c.expectError("INSERT INTO u VALUES ('ALICE', 'x')", "Duplicate entry 'ALICE' for key 'uk_name'");
    try c.expectRows("SELECT name FROM u WHERE name = 'BOB'", "bob\n");
    try c.expectRows("SELECT count(*) FROM u WHERE code = 'a'", "1\n");
    try c.expectRows("SELECT name FROM u ORDER BY name", "Alice\nbob\n");
    try c.expectRows("SELECT sql FROM sqlite_schema WHERE name = 'u'", "CREATE TABLE \"u\"(\"name\" TEXT NOT NULL COLLATE NOCASE, \"code\" TEXT COLLATE BINARY) STRICT\n");
    try c.expectRows("SELECT name FROM sqlite_schema WHERE type = 'index' ORDER BY name", "u$code\nu$uk_name\n");
}

test "mariadb: DDL, catalog, SHOW and DESCRIBE" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec(
        \\CREATE TABLE IF NOT EXISTS `users` (
        \\  `id` int(11) unsigned NOT NULL AUTO_INCREMENT COMMENT 'pk',
        \\  `email` varchar(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL,
        \\  `status` enum('active','banned') NOT NULL DEFAULT 'active',
        \\  `score` decimal(10,2) DEFAULT NULL,
        \\  `meta` json DEFAULT NULL,
        \\  `created_at` timestamp NOT NULL DEFAULT current_timestamp(),
        \\  `updated_at` datetime DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,
        \\  PRIMARY KEY (`id`),
        \\  UNIQUE KEY `email` (`email`),
        \\  KEY `idx_status` (`status`, `created_at`)
        \\) ENGINE=InnoDB AUTO_INCREMENT=5 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci COMMENT='Users';
    );
    try c.expectRows("SHOW TABLES", "users\n");
    try c.expectColumns("SHOW TABLES", "Tables_in_main");
    try c.expectRows("DESCRIBE users",
        \\id|int(11) unsigned|NO|PRI|NULL|auto_increment
        \\email|varchar(255)|NO|UNI|NULL|
        \\status|enum('active','banned')|NO|MUL|active|
        \\score|decimal(10,2)|YES||NULL|
        \\meta|longtext|YES||NULL|
        \\created_at|timestamp|NO||current_timestamp()|
        \\updated_at|datetime|YES||NULL|on update current_timestamp()
        \\
    );
    try c.expectColumns("SHOW COLUMNS FROM users", "Field|Type|Null|Key|Default|Extra");
    try c.exec("INSERT INTO users (email, meta) VALUES ('x@y', '{\"a\":1}')");
    try c.expectRows("SELECT id, status, length(created_at), updated_at FROM users", "5|active|19|NULL\n");
    try c.expectError("INSERT INTO users (email, meta) VALUES ('z@y', 'not json')", "CONSTRAINT `meta` failed for `main`.`users`");
    try c.exec("UPDATE users SET score = 1.5");
    try c.expectRows("SELECT score, updated_at IS NOT NULL FROM users", "1.5|1\n");
    try c.expectRows("SHOW INDEX FROM users", "users|0|PRIMARY|1|id|A|NULL|NULL|NULL||BTREE|||NO\n" ++
        "users|0|email|1|email|A|NULL|NULL|NULL||BTREE|||NO\n" ++
        "users|1|idx_status|1|status|A|NULL|NULL|NULL||BTREE|||NO\n" ++
        "users|1|idx_status|2|created_at|A|NULL|NULL|NULL||BTREE|||NO\n");
    // The second CREATE IF NOT EXISTS does nothing.
    try c.exec("CREATE TABLE IF NOT EXISTS users (x INT)");
    try c.expectRows("SHOW WARNINGS", "Note|1050|Table 'users' already exists\n");
    // Indexes, views, ALTER, DROP.
    try c.exec("CREATE INDEX idx_score ON users (score)");
    try c.exec("DROP INDEX idx_score ON users");
    try c.exec("CREATE VIEW v AS SELECT id, IF(status = 'active', 1, 0) AS on_ FROM users WHERE email <> \"\"");
    try c.expectRows("SELECT * FROM v", "5|1\n");
    try c.exec("CREATE OR REPLACE VIEW v AS SELECT id FROM users");
    try c.expectRows("SELECT * FROM v", "5\n");
    try c.exec("ALTER TABLE users ADD COLUMN nick VARCHAR(3) DEFAULT 'abc'");
    try c.expectError("UPDATE users SET nick = 'abcd'", "Data too long for column 'nick' at row 1");
    try c.exec("ALTER TABLE users RENAME TO people");
    try c.expectRows("SELECT nick FROM people", "abc\n");
    try c.exec("DROP VIEW v; DROP TABLE people; DROP TABLE IF EXISTS people");
    try c.expectError("DROP TABLE people", "Unknown table 'main.people'");
    try c.expectRows("SELECT count(*) FROM xq_catalog", "0\n");
}

test "mariadb: transactions, USE, user variables, LIMIT on DML" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a INT)");
    try c.exec("START TRANSACTION; INSERT INTO t VALUES (1); SAVEPOINT s1; INSERT INTO t VALUES (2); ROLLBACK TO SAVEPOINT s1; COMMIT");
    try c.expectRows("SELECT a FROM t", "1\n");
    try c.exec("BEGIN; INSERT INTO t VALUES (9); ROLLBACK WORK");
    try c.expectRows("SELECT count(*) FROM t", "1\n");
    try c.exec("USE main");
    try c.expectError("USE nope", "Unknown database 'nope'");
    try c.exec("SET @x = 5, @y := 'a'");
    try c.expectRows("SELECT @x + 1, @y, @z, @w := 3, @w", "6|a|NULL|3|3\n");
    try c.exec("INSERT INTO t VALUES (2), (3), (4), (5)");
    try c.exec("DELETE FROM t ORDER BY a DESC LIMIT 2");
    try c.expectRows("SELECT a FROM t ORDER BY a", "1\n2\n3\n");
    try c.exec("UPDATE t SET a = a * 10 ORDER BY a LIMIT 1");
    try c.expectRows("SELECT a FROM t ORDER BY a", "2\n3\n10\n");
    try c.exec("LOCK TABLES t WRITE; UNLOCK TABLES");
    try c.exec("SET foreign_key_checks = 0; SET autocommit = 1; SET time_zone = '+00:00'");
    // Back to SQLite.
    try c.exec("PRAGMA xq_dialect = 'sqlite'");
    try c.expectRows("SELECT 'a' || 'b', 'a' IN ('A', 'b'), 'a' IN ('A')", "ab|0|0\n");
}

test "mariadb: autocommit" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE p (id INT PRIMARY KEY); CREATE TABLE t (a INT, FOREIGN KEY (a) REFERENCES p (id)); INSERT INTO p VALUES (1), (2), (3)");
    // Without a transaction COMMIT and ROLLBACK do nothing.
    try c.exec("COMMIT; ROLLBACK; COMMIT AND CHAIN; ROLLBACK RELEASE");
    try c.expectRows("SELECT @@autocommit, @@in_transaction", "1|0\n");
    try c.exec("SET autocommit = 0");
    try c.expectRows("SELECT @@autocommit, @@in_transaction", "0|0\n");
    // A write opens a transaction, which keeps its RETURNING rows.
    try c.expectRows("INSERT INTO t VALUES (1), (2) RETURNING a", "1\n2\n");
    try c.expectRows("SELECT @@in_transaction, count(*) FROM t", "1|2\n");
    try c.exec("ROLLBACK");
    try c.expectRows("SELECT @@in_transaction, count(*) FROM t", "0|0\n");
    try c.exec("INSERT INTO t VALUES (1); COMMIT; UPDATE t SET a = 2; ROLLBACK; DELETE FROM t; ROLLBACK");
    try c.expectRows("SELECT a FROM t", "1\n");
    // A statement that fails at its end leaves nothing in a transaction.
    try c.expectError("DELETE FROM p", "Cannot delete or update a parent row: a foreign key constraint fails (`main`.`t`, CONSTRAINT `t_ibfk_1` FOREIGN KEY (`a`) REFERENCES `p` (`id`))");
    try c.exec("COMMIT");
    try c.expectRows("SELECT count(*) FROM p", "3\n");
    // A savepoint may be the first statement; its RELEASE commits nothing.
    try c.exec("SAVEPOINT s; INSERT INTO t VALUES (2); RELEASE SAVEPOINT s; ROLLBACK");
    try c.expectRows("SELECT count(*) FROM t", "1\n");
    try c.exec("SAVEPOINT s; INSERT INTO t VALUES (2); SAVEPOINT u; INSERT INTO t VALUES (3); ROLLBACK TO u; COMMIT");
    try c.expectRows("SELECT count(*) FROM t", "2\n");
    // Turned on, it commits; already on, it does not.
    try c.exec("DELETE FROM t WHERE a = 2; SET autocommit = 1");
    try c.expectRows("SELECT @@autocommit, @@in_transaction", "1|0\n");
    try c.exec("ROLLBACK");
    try c.expectRows("SELECT count(*) FROM t", "1\n");
    try c.exec("START TRANSACTION; DELETE FROM t; SET autocommit = 1");
    try c.expectRows("SELECT @@in_transaction", "1\n");
    try c.exec("ROLLBACK; INSERT INTO t VALUES (3)");
    try c.expectRows("SELECT count(*), @@in_transaction FROM t", "2|0\n");
    // START TRANSACTION commits the open one; AND CHAIN begins the next.
    try c.exec("BEGIN; DELETE FROM t WHERE a = 3; BEGIN; DELETE FROM t; ROLLBACK");
    try c.expectRows("SELECT count(*), @@in_transaction FROM t", "1|0\n");
    try c.exec("BEGIN; INSERT INTO t VALUES (2); COMMIT AND CHAIN; DELETE FROM t; ROLLBACK AND CHAIN");
    try c.expectRows("SELECT count(*), @@in_transaction FROM t", "2|1\n");
    try c.exec("ROLLBACK AND NO CHAIN");
    // Outside a transaction a savepoint is gone with its statement.
    try c.exec("SAVEPOINT s");
    try c.expectRows("SELECT @@in_transaction", "0\n");
}

test "mariadb: errors" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.expectError("SELEC 1", "You have an error in your SQL syntax; check the manual that corresponds to your MariaDB server version for the right syntax to use near 'SELEC 1' at line 1");
    try c.expectError("SELECT 1 FROM", "You have an error in your SQL syntax; check the manual that corresponds to your MariaDB server version for the right syntax to use near '' at line 1");
    try c.expectError("SELECT * FROM nope", "Table 'main.nope' doesn't exist");
    try c.exec("  -- just a comment\n ");
    try c.exec(";;");
}

test "mariadb: CHECK, generated columns, foreign keys, DEFAULT" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec(
        \\CREATE TABLE p (
        \\  id INT PRIMARY KEY,
        \\  start INT, `end` INT,
        \\  price DECIMAL(6,2) NOT NULL DEFAULT 1.50 CHECK (price >= 0),
        \\  label VARCHAR(10) DEFAULT 'it\'s',
        \\  span INT AS (`end` - start) VIRTUAL,
        \\  CONSTRAINT chk_order CHECK (start <= `end` && start >= 0)
        \\)
    );
    try c.exec("INSERT INTO p (id, start, end) VALUES (1, 2, 5)");
    try c.expectRows("SELECT price, label, span, end FROM p", "1.5|it's|3|5\n");
    try c.expectError("INSERT INTO p (id, start, end) VALUES (2, 5, 1)", "CONSTRAINT `chk_order` failed for `main`.`p`");
    try c.expectError("INSERT INTO p (id, price) VALUES (3, -1)", "CONSTRAINT `price` failed for `main`.`p`");
    try c.exec("UPDATE p SET price = 9, label = DEFAULT");
    try c.expectRows("SELECT price, label FROM p", "9.0|it's\n");
    try c.exec("CREATE TABLE ch (id INT AUTO_INCREMENT PRIMARY KEY, pid INT, FOREIGN KEY (pid) REFERENCES p (id) ON DELETE CASCADE)");
    try c.exec("SET foreign_key_checks = 1");
    try c.expectRows("SELECT @@foreign_key_checks", "1\n");
    try c.exec("INSERT INTO ch (pid) VALUES (1), (1)");
    try c.expectError("INSERT INTO ch (pid) VALUES (42)", "Cannot add or update a child row: a foreign key constraint fails (`main`.`ch`, CONSTRAINT `ch_ibfk_1` FOREIGN KEY (`pid`) REFERENCES `p` (`id`))");
    try c.exec("DELETE FROM p");
    try c.expectRows("SELECT count(*) FROM ch", "0\n");
}

test "mariadb: information_schema" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(20) NOT NULL DEFAULT 'x'); CREATE VIEW v AS SELECT id FROM t");
    try c.expectRows("SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES ORDER BY TABLE_NAME", "main|t|BASE TABLE\nmain|v|VIEW\n");
    try c.expectRows("SELECT COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA FROM information_schema.columns WHERE table_name = 'T' AND table_schema = 'main' ORDER BY ORDINAL_POSITION",
        \\id|int|int(11)|NO|NULL|PRI|auto_increment
        \\name|varchar|varchar(20)|NO|x||
        \\
    );
    try c.expectRows("SELECT count(*) FROM information_schema.tables t JOIN information_schema.columns c ON c.table_name = t.table_name WHERE t.table_type = 'VIEW'", "1\n");
    try c.expectRows("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA", "main\n");
    try c.expectError("SELECT * FROM information_schema.nope", "Unknown table 'nope' in information_schema");
}

test "mariadb: names, parameters and the file seen from SQLite" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE Items (Id INT PRIMARY KEY, Label CHAR(5))");
    try c.exec("INSERT INTO items (ID, label) VALUES (1, 'ab  ')");
    try c.expectRows("SELECT ITEMS.LABEL, length(label) FROM ITEMS", "ab|2\n");
    try c.expectRows("SHOW TABLES LIKE 'it%'", "Items\n");
    try c.expectRows("SHOW CREATE TABLE items",
        \\Items|CREATE TABLE `Items` (
        \\  `Id` int(11) NOT NULL,
        \\  `Label` char(5) DEFAULT NULL,
        \\  PRIMARY KEY (`Id`)
        \\) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
        \\
    );
    try c.expectError("INSERT INTO items (id) VALUES (NULL)", "Column 'Id' cannot be null");
    // A parameter is converted like a literal.
    const api = @import("../../vdbe/api.zig");
    var stmt: ?*@import("../../vdbe/vdbe_int.zig").Vdbe = null;
    try testing.expectEqual(int.RC.OK, @import("../../sql/prepare.zig").prepareV2(c.db, "INSERT INTO items VALUES (?, ?)", &stmt, null));
    _ = api.bindInt64(stmt.?, 1, 2);
    _ = api.bindText(stmt.?, 2, "toolong");
    try testing.expectEqual(int.RC.ERROR, api.step(stmt.?));
    _ = api.finalize(stmt.?);
    try c.expectRows("SELECT count(*) FROM items", "1\n");
    // The file is SQLite's: the SQLite dialect reads it, and the STRICT
    // types hold there too.
    try c.reopen();
    try c.expectRows("SELECT typeof(Id), Label FROM Items", "integer|ab\n");
    try c.expectError("INSERT INTO Items VALUES (3, x'00')", "cannot store BLOB value in TEXT column Items.Label");
    try c.expectRows("PRAGMA integrity_check", "ok\n");
}

/// An expression of MariaDB, what it gives, the declared type of a
/// column holding it, and SQL literals (in both dialects) of the value
/// and of another value.
const Same = struct { e: []const u8, ty: []const u8, rows: []const u8, lit: []const u8, wrong: []const u8 };

const same_cases = [_]Same{
    .{ .e = "7 / 2", .ty = "DOUBLE", .rows = "3.5", .lit = "3.5", .wrong = "3" },
    .{ .e = "'7' / 2", .ty = "DOUBLE", .rows = "3.5", .lit = "3.5", .wrong = "3" },
    .{ .e = "7 DIV 2", .ty = "INT", .rows = "3", .lit = "3", .wrong = "4" },
    .{ .e = "-7 DIV 2", .ty = "INT", .rows = "-3", .lit = "-3", .wrong = "-4" },
    .{ .e = "5 XOR 0", .ty = "INT", .rows = "1", .lit = "1", .wrong = "0" },
    .{ .e = "5 ^ 3", .ty = "INT", .rows = "6", .lit = "6", .wrong = "7" },
    .{ .e = "UCASE('ab')", .ty = "VARCHAR(10)", .rows = "AB", .lit = "'AB'", .wrong = "'x'" },
    .{ .e = "CHAR_LENGTH('é') + LENGTH('é')", .ty = "INT", .rows = "3", .lit = "3", .wrong = "2" },
    .{ .e = "GREATEST(1, 5, 3)", .ty = "INT", .rows = "5", .lit = "5", .wrong = "1" },
    .{ .e = "'2024-01-31' + INTERVAL 1 MONTH", .ty = "VARCHAR(20)", .rows = "2024-02-29", .lit = "'2024-02-29'", .wrong = "'2024-03-01'" },
    .{ .e = "CONCAT('a', NULL)", .ty = "VARCHAR(10)", .rows = "NULL", .lit = "NULL", .wrong = "'a'" },
    .{ .e = "CONCAT('a', 1)", .ty = "VARCHAR(10)", .rows = "a1", .lit = "'a1'", .wrong = "'a'" },
    .{ .e = "LEFT('hello', 2)", .ty = "VARCHAR(10)", .rows = "he", .lit = "'he'", .wrong = "'h'" },
    .{ .e = "FLOOR(2.5) + MOD(7, 3)", .ty = "INT", .rows = "3", .lit = "3", .wrong = "2" },
    .{ .e = "CAST('3.456' AS DECIMAL(5,2))", .ty = "DOUBLE", .rows = "3.46", .lit = "3.46", .wrong = "3.456" },
    .{ .e = "IF(1 > 2, 'y', 'n')", .ty = "VARCHAR(1)", .rows = "n", .lit = "'n'", .wrong = "'y'" },
    .{ .e = "'a_C' LIKE 'A\\_%'", .ty = "INT", .rows = "1", .lit = "1", .wrong = "0" },
    .{ .e = "TIMESTAMPDIFF(DAY, '2024-01-01', '2024-01-31')", .ty = "INT", .rows = "30", .lit = "30", .wrong = "31" },
    .{ .e = "1 || 0 && 0", .ty = "INT", .rows = "1", .lit = "1", .wrong = "0" },
};

test "mariadb: an expression means the same in a query, a CHECK, a DEFAULT, a generated column and a view" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    var buf: [1024]u8 = undefined;
    var buf2: [256]u8 = undefined;
    var buf3: [128]u8 = undefined;
    for (same_cases, 0..) |x, i| {
        try c.exec(try std.fmt.bufPrint(&buf, "CREATE TABLE t{d} (id INT PRIMARY KEY, v {s} CHECK (v <=> ({s})), d {s} DEFAULT ({s}), g {s} AS ({s}) VIRTUAL)", .{ i, x.ty, x.e, x.ty, x.e, x.ty, x.e }));
        try c.exec(try std.fmt.bufPrint(&buf, "CREATE VIEW v{d} AS SELECT {s} AS x", .{ i, x.e }));
        try c.expectRows(try std.fmt.bufPrint(&buf, "SELECT {s}", .{x.e}), try std.fmt.bufPrint(&buf2, "{s}\n", .{x.rows}));
        try c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO t{d} (id, v) VALUES (1, {s})", .{ i, x.e }));
    }
    // Read by this dialect, then by the SQLite dialect (which compiles
    // what the schema keeps as written).
    for ([_]@import("../dialect.zig").Dialect{ .mariadb, .sqlite }) |d| {
        main_mod.setDialect(c.db, d);
        for (same_cases, 0..) |x, i| {
            try c.exec(try std.fmt.bufPrint(&buf, "DELETE FROM t{d} WHERE id = 2", .{i}));
            try c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO t{d} (id, v) VALUES (2, {s})", .{ i, x.lit }));
            try c.expectRows(try std.fmt.bufPrint(&buf, "SELECT v, d, g FROM t{d} ORDER BY id", .{i}), try std.fmt.bufPrint(&buf2, "{s}|{s}|{s}\n{s}|{s}|{s}\n", .{ x.rows, x.rows, x.rows, x.rows, x.rows, x.rows }));
            try c.expectRows(try std.fmt.bufPrint(&buf, "SELECT x FROM v{d}", .{i}), try std.fmt.bufPrint(&buf2, "{s}\n", .{x.rows}));
            try c.expectError(try std.fmt.bufPrint(&buf, "INSERT INTO t{d} (id, v) VALUES (3, {s})", .{ i, x.wrong }), if (d == .sqlite) "CHECK constraint failed: v" else try std.fmt.bufPrint(&buf3, "CONSTRAINT `v` failed for `main`.`t{d}`", .{i}));
        }
    }
    // The schema calls the engine functions lowering calls, not a
    // token-level translation (* 1.0 /).
    main_mod.setDialect(c.db, .mariadb);
    try c.expectRows("SELECT sql FROM sqlite_schema WHERE name = 'v2'", "CREATE VIEW \"v2\" AS SELECT xq_div(7, 2) AS \"x\"\n");
    try c.expectRows("SELECT sql FROM sqlite_schema WHERE name = 'v0'", "CREATE VIEW \"v0\" AS SELECT (CAST(7 AS REAL) / 2) AS \"x\"\n");
    try c.expectRows("SELECT instr(lower(sql), 'xq_mariadb_left(') > 0 FROM sqlite_schema WHERE name = 't12'", "1\n");
    try c.expectColumns("SELECT 7 / 2, 7 DIV 2 AS q, `id` FROM t0", "7 / 2|q|id");
}

test "mariadb: variables and parameters are not kept in the schema" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.expectError("CREATE TABLE t (a INT DEFAULT (@x))", "Function or expression '@x' cannot be used in the DEFAULT clause of `a`");
    try c.expectError("CREATE TABLE t (a INT CHECK (a > @@sql_mode))", "Function or expression '@@sql_mode' cannot be used in the CHECK clause of `a`");
    try c.expectError("CREATE TABLE t (a INT, b INT AS (a + @x))", "Function or expression '@x' cannot be used in the GENERATED ALWAYS AS clause of `b`");
    try c.expectError("CREATE VIEW v AS SELECT @x", "View's SELECT contains a variable or parameter");
    try c.expectError("CREATE VIEW v AS SELECT 1 FROM (SELECT ?) s", "View's SELECT contains a variable or parameter");
    try c.exec("SET @x = 1");
    try c.expectRows("SELECT @x + 1", "2\n");
}

test "mariadb: RENAME TABLE renames the table's indexes" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (id INT PRIMARY KEY, a INT, b VARCHAR(5), UNIQUE KEY ua (a), KEY ib (b, a DESC))");
    try c.exec("INSERT INTO t VALUES (1, 10, 'x'), (2, 20, 'y')");
    try c.exec("RENAME TABLE t TO u");
    try c.expectRows("SELECT name FROM sqlite_schema WHERE type = 'index' ORDER BY name", "u$ib\nu$ua\n");
    try c.expectRows("SHOW INDEX FROM u", "u|0|PRIMARY|1|id|A|NULL|NULL|NULL||BTREE|||NO\n" ++
        "u|0|ua|1|a|A|NULL|NULL|NULL|YES|BTREE|||NO\n" ++
        "u|1|ib|1|b|A|NULL|NULL|NULL|YES|BTREE|||NO\n" ++
        "u|1|ib|2|a|D|NULL|NULL|NULL|YES|BTREE|||NO\n");
    try c.expectRows("SHOW CREATE TABLE u",
        \\u|CREATE TABLE `u` (
        \\  `id` int(11) NOT NULL,
        \\  `a` int(11) DEFAULT NULL,
        \\  `b` varchar(5) DEFAULT NULL,
        \\  PRIMARY KEY (`id`),
        \\  UNIQUE KEY `ua` (`a`),
        \\  KEY `ib` (`b`,`a`)
        \\) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci
        \\
    );
    try c.expectError("INSERT INTO u VALUES (3, 10, 'z')", "Duplicate entry '10' for key 'ua'");
    try c.exec("ALTER TABLE u RENAME TO w");
    try c.expectRows("SELECT name FROM sqlite_schema WHERE type = 'index' ORDER BY name", "w$ib\nw$ua\n");
    try c.exec("DROP INDEX ib ON w");
    try c.exec("ALTER TABLE w DROP INDEX ua");
    try c.expectRows("SELECT count(*) FROM sqlite_schema WHERE type = 'index'", "0\n");
    try c.expectRows("SELECT a FROM w ORDER BY id", "10\n20\n");
    try c.expectRows("PRAGMA integrity_check", "ok\n");
}

test "mariadb: ANALYZE TABLE" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec("CREATE TABLE t (a INT PRIMARY KEY, b INT, KEY kb (b)); INSERT INTO t VALUES (1,1),(2,1),(3,2); CREATE VIEW v AS SELECT a FROM t");
    try c.expectColumns("ANALYZE TABLE t", "Table|Op|Msg_type|Msg_text");
    try c.expectRows("ANALYZE NO_WRITE_TO_BINLOG TABLE t, nosuch, v",
        \\main.t|analyze|status|OK
        \\main.nosuch|analyze|Error|Table 'main.nosuch' doesn't exist
        \\main.nosuch|analyze|status|Operation failed
        \\main.v|analyze|Error|'main.v' is not of type 'BASE TABLE'
        \\main.v|analyze|status|Operation failed
        \\
    );
    try c.expectRows("ANALYZE LOCAL TABLE main.t PERSISTENT FOR ALL", "main.t|analyze|status|Engine-independent statistics collected\nmain.t|analyze|status|OK\n");
    try c.expectRows("SELECT tbl, idx, stat FROM sqlite_stat1", "t|t$kb|3 2\n");
    // Several tables in one statement.
    try c.exec("CREATE TABLE u (x INT, KEY kx (x)); INSERT INTO u VALUES (1),(1)");
    try c.expectRows("ANALYZE TABLE t, u, t", "main.t|analyze|status|OK\nmain.u|analyze|status|OK\nmain.t|analyze|status|OK\n");
    try c.expectRows("SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl", "t|t$kb|3 2\nu|u$kx|2 2\n");
}

test "mariadb: CREATE DATABASE, USE and db.t" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec(
        \\CREATE TABLE t (a INT);
        \\INSERT INTO t VALUES (1);
        \\CREATE DATABASE sales;
        \\CREATE SCHEMA IF NOT EXISTS sales;
    );
    try c.expectRows("SHOW WARNINGS", "Note|1007|Can't create database 'sales'; database exists\n");
    try c.expectError("CREATE DATABASE sales", "Can't create database 'sales'; database exists");
    try c.expectError("CREATE DATABASE main", "Can't create database 'main'; database exists");
    try c.expectError("CREATE DATABASE `a.b`", "Incorrect database name 'a.b'");
    try c.exec(
        \\CREATE TABLE sales.orders (id INT AUTO_INCREMENT PRIMARY KEY, item VARCHAR(5) NOT NULL, KEY ix (item)) AUTO_INCREMENT=10;
        \\INSERT INTO sales.orders (item) VALUES ('a'), ('b');
        \\CREATE TABLE sales.t (a INT);
        \\INSERT INTO sales.t VALUES (2);
    );
    try c.expectColumns("SELECT DATABASE()", "DATABASE()");
    try c.expectRows("SELECT DATABASE(), SCHEMA()", "main|main\n");
    try c.expectRows("SELECT t.a, sales.orders.id, o.item FROM t, sales.orders JOIN sales.orders o USING (id) ORDER BY o.id", "1|10|a\n1|11|b\n");
    try c.expectRows("SELECT a FROM sales.t", "2\n");
    // USE: unqualified names are in the current database.
    try c.exec("USE sales");
    try c.expectRows("SELECT DATABASE(), a FROM t", "sales|2\n");
    try c.expectRows("SELECT m.a, t.a FROM main.t m, t", "1|2\n");
    try c.exec(
        \\UPDATE orders SET item = 'z' WHERE orders.id = 10;
        \\DELETE FROM orders WHERE item = 'b';
        \\INSERT INTO orders (item) VALUES ('c');
        \\INSERT INTO orders (id, item) VALUES (12, 'd') ON DUPLICATE KEY UPDATE item = CONCAT(orders.item, '!');
    );
    try c.expectRows("SELECT id, item FROM orders ORDER BY id", "10|z\n12|c!\n");
    try c.expectRows("WITH t AS (SELECT 42 AS a) SELECT a FROM t", "42\n");
    try c.exec("CREATE TEMPORARY TABLE tmp (z INT); INSERT INTO tmp VALUES (9)");
    try c.expectRows("SELECT z FROM tmp", "9\n");
    try c.exec("CREATE VIEW v AS SELECT t.a, m.a AS b FROM t JOIN main.t m");
    try c.expectRows("SELECT a, b FROM v", "2|1\n");
    try c.exec("CREATE TABLE items (id INT PRIMARY KEY, o INT, FOREIGN KEY (o) REFERENCES orders (id))");
    try c.exec("CREATE SEQUENCE s");
    try c.expectRows("SELECT NEXT VALUE FOR s, NEXT VALUE FOR sales.s, nextval(s)", "1|2|3\n");
    try c.expectRows("SHOW TABLES", "items\norders\nt\nv\n");
    try c.expectColumns("SHOW TABLES", "Tables_in_sales");
    try c.expectRows("SHOW FULL TABLES FROM main", "t|BASE TABLE\n");
    try c.expectRows("SHOW INDEX FROM orders", "orders|0|PRIMARY|1|id|A|NULL|NULL|NULL||BTREE|||NO\norders|1|ix|1|item|A|NULL|NULL|NULL||BTREE|||NO\n");
    try c.expectRows("SHOW COLUMNS FROM orders", "id|int(11)|NO|PRI|NULL|auto_increment\nitem|varchar(5)|NO|MUL|NULL|\n");
    try c.expectRows("SHOW DATABASES", "information_schema\nmain\nsales\n");
    try c.expectRows("SHOW CREATE DATABASE sales", "sales|CREATE DATABASE `sales` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_uca1400_ai_ci */\n");
    // MariaDB's errors.
    try c.expectError("SELECT * FROM nope", "Table 'sales.nope' doesn't exist");
    try c.expectError("SELECT * FROM nodb.t", "Table 'nodb.t' doesn't exist");
    try c.expectError("CREATE TABLE nodb.t (a INT)", "Unknown database 'nodb'");
    try c.expectError("CREATE TABLE orders (a INT)", "Table 'orders' already exists");
    try c.expectError("DROP TABLE nope", "Unknown table 'sales.nope'");
    try c.expectError("USE nodb", "Unknown database 'nodb'");
    try c.expectError("SHOW TABLES FROM nodb", "Unknown database 'nodb'");
    try c.expectError("DROP DATABASE nodb", "Can't drop database 'nodb'; database doesn't exist");
    try c.expectError("DROP DATABASE main", "xqlite: database 'main' cannot be dropped");
    // information_schema shows the database and the bare name.
    try c.expectRows("SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME LIKE 't%' ORDER BY 2", "sales|t|BASE TABLE\n");
    try c.expectRows("SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES WHERE TABLE_NAME = 'T' ORDER BY 1", "main|t\nsales|t\n");
    try c.expectRows("SELECT COLUMN_NAME, COLUMN_TYPE, EXTRA FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = 'sales' AND TABLE_NAME = 'orders' ORDER BY ORDINAL_POSITION", "id|int(11)|auto_increment\nitem|varchar(5)|\n");
    try c.expectRows("SELECT SCHEMA_NAME, DEFAULT_CHARACTER_SET_NAME FROM information_schema.SCHEMATA ORDER BY 1", "main|utf8mb4\nsales|utf8mb4\n");
    try c.expectRows("SELECT TABLE_NAME, INDEX_NAME, COLUMN_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = 'sales' ORDER BY 1, 2", "items|PRIMARY|id\norders|ix|item\norders|PRIMARY|id\n");
    try c.expectRows("SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.VIEWS", "sales|v\n");
    // A prepared statement is compiled again in the new database.
    const api = @import("../../vdbe/api.zig");
    const vi = @import("../../vdbe/vdbe_int.zig");
    var stmt: ?*vi.Vdbe = null;
    try testing.expectEqual(int.RC.OK, @import("../../sql/prepare.zig").prepareV2(c.db, "SELECT a FROM t", &stmt, null));
    defer _ = api.finalize(stmt.?);
    try testing.expectEqual(int.RC.ROW, api.step(stmt.?));
    try testing.expectEqual(@as(i64, 2), api.columnInt64(stmt.?, 0));
    _ = api.reset(stmt.?);
    try c.exec("USE main");
    try testing.expectEqual(int.RC.ROW, api.step(stmt.?));
    try testing.expectEqual(@as(i64, 1), api.columnInt64(stmt.?, 0));
    _ = api.reset(stmt.?);
    // Tables move between the databases of main.
    try c.exec("ALTER TABLE sales.t RENAME TO sales.t2; RENAME TABLE sales.orders TO main.orders");
    try c.expectRows("SHOW TABLES FROM sales", "items\nt2\nv\n");
    try c.exec("INSERT INTO orders (item) VALUES ('e')");
    try c.expectRows("SELECT id, item FROM orders ORDER BY id", "10|z\n12|c!\n13|e\n");
    try c.expectRows("SHOW INDEX FROM orders", "orders|0|PRIMARY|1|id|A|NULL|NULL|NULL||BTREE|||NO\norders|1|ix|1|item|A|NULL|NULL|NULL||BTREE|||NO\n");
    // The SQLite dialect (and sqlite3) see the mangled names.
    main_mod.setDialect(c.db, .sqlite);
    try c.expectRows("SELECT a FROM \"sales.t2\"", "2\n");
    try c.expectRows("SELECT name FROM sqlite_schema WHERE name LIKE 'sales.%' ORDER BY name", "sales.items\nsales.t2\nsales.v\n");
    try c.expectRows("SELECT name FROM xq_sequence", "sales.s\n");
    main_mod.setDialect(c.db, .mariadb);
    // DROP DATABASE drops everything in it; the current database is then none.
    try c.exec("USE sales; DROP DATABASE sales");
    try c.expectRows("SELECT DATABASE() IS NULL", "1\n");
    try c.expectError("SELECT * FROM t", "No database selected");
    try c.expectError("SHOW TABLES", "No database selected");
    try c.expectRows("SELECT a FROM main.t", "1\n");
    try c.exec("DROP DATABASE IF EXISTS sales");
    try c.expectRows("SHOW WARNINGS", "Note|1008|Can't drop database 'sales'; database doesn't exist\n");
    main_mod.setDialect(c.db, .sqlite);
    try c.expectRows("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'sales.%'", "0\n");
    try c.expectRows("SELECT count(*) FROM xq_catalog WHERE tbl LIKE 'sales.%' OR col = 'sales'", "0\n");
    try c.expectRows("SELECT count(*) FROM xq_sequence", "0\n");
    try c.expectRows("PRAGMA integrity_check", "ok\n");
}

test "mariadb: USE an attached database" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    try c.exec(
        \\ATTACH ':memory:' AS aux;
        \\USE aux;
        \\CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, v VARCHAR(3));
        \\INSERT INTO t (v) VALUES ('a');
    );
    try c.expectRows("SELECT DATABASE(), id, v FROM t", "aux|1|a\n");
    try c.expectRows("SELECT name FROM aux.sqlite_schema WHERE type = 'table' AND name = 't'", "t\n");
    try c.expectRows("SHOW TABLES", "t\n");
    try c.expectError("DROP DATABASE aux", "xqlite: database 'aux' is a SQLite database (use DETACH)");
    try c.exec("USE main");
    try c.expectRows("SELECT v FROM t", "a\n");
}

test "mariadb: READ ONLY transactions" {
    var c: Conn = undefined;
    try open(&c);
    defer c.close();
    const no = "Cannot execute statement in a READ ONLY transaction";
    const late = "Transaction characteristics can't be changed while a transaction is in progress";
    try c.exec(
        \\CREATE TABLE t (a INT PRIMARY KEY); INSERT INTO t VALUES (1);
        \\CREATE TEMPORARY TABLE tt (id INT AUTO_INCREMENT PRIMARY KEY, a INT);
        \\CREATE SEQUENCE s;
        \\START TRANSACTION READ ONLY;
    );
    for ([_][:0]const u8{
        "INSERT INTO t VALUES (2)",         "UPDATE t SET a = 2 WHERE a = 9",   "DELETE FROM t",
        "SELECT * FROM t FOR UPDATE",       "SELECT NEXT VALUE FOR s",          "INSERT INTO tt (a) SELECT NEXT VALUE FOR s",
        "CREATE TABLE u (a INT)",           "CREATE TEMPORARY TABLE u (a INT)", "DROP TABLE t",
        "DROP TABLE nosuch",                "ALTER TABLE t ADD b INT",          "TRUNCATE TABLE tt",
        "CREATE INDEX i ON t (a)",          "RENAME TABLE t TO u",              "CREATE VIEW v AS SELECT 1",
        "LOCK TABLES t READ, t AS x WRITE",
    }) |sql| {
        try c.expectError(sql, no);
        try std.testing.expectEqual(@as(u32, 1792), c.db.err_state.?.number);
        try std.testing.expectEqualStrings("25006", &c.db.err_state.?.sqlstate);
    }
    try c.expectError("SET TRANSACTION READ WRITE", late);
    try c.expectError("SET @@tx_read_only = 0", late);
    // Temporary tables are written; the variable is the session's.
    try c.exec("INSERT INTO tt (a) SELECT a FROM t; UPDATE tt SET a = 7; LOCK TABLES tt WRITE");
    try c.expectRows("SELECT id, a, @@tx_read_only, @@in_transaction FROM tt", "1|7|0|1\n");
    try c.expectRows("SELECT * FROM t LOCK IN SHARE MODE", "1\n");
    // AND CHAIN keeps it; the next one is as the session's.
    try c.exec("COMMIT AND CHAIN");
    try c.expectError("DELETE FROM t", no);
    try c.exec("COMMIT; INSERT INTO t VALUES (2)");
    // SET TRANSACTION: the next transaction, or statement on a table.
    try c.exec("SET TRANSACTION READ ONLY");
    try c.expectError("DELETE FROM t", no);
    try c.expectRows("SELECT count(*), @@transaction_read_only FROM t", "2|0\n");
    try c.exec("INSERT INTO t VALUES (3); SET @@transaction_read_only = 1; BEGIN");
    try c.expectError("DELETE FROM t", no);
    try c.exec("ROLLBACK; DELETE FROM t WHERE a = 3; SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY; START TRANSACTION READ WRITE; INSERT INTO t VALUES (3); COMMIT");
    // SET SESSION: each from now on, not the open one.
    try c.exec("BEGIN; SET SESSION TRANSACTION READ ONLY; INSERT INTO t VALUES (4); COMMIT");
    try c.expectRows("SELECT @@tx_read_only, @@session.transaction_read_only", "1|1\n");
    try c.expectError("DELETE FROM t", no);
    try c.expectError("DROP TABLE t", no);
    try c.exec("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ WRITE; DELETE FROM t WHERE a = 4; COMMIT");
    try c.exec("SET transaction_read_only = OFF; DELETE FROM t WHERE a = 3");
    try c.expectRows("SELECT * FROM t", "1\n2\n");
    inline for (.{ "START TRANSACTION READ ONLY, READ WRITE", "SET TRANSACTION", "SET TRANSACTION READ", "SET TRANSACTION ISOLATION LEVEL READ", "START TRANSACTION WITH SNAPSHOT" }) |sql| {
        try std.testing.expectError(error.ExecFailed, c.exec(sql));
    }
}

test "DROP COLUMN of a column a view names, in every dialect" {
    const Dialect = @import("../dialect.zig").Dialect;
    for ([_]Dialect{ .mariadb, .mssql, .oracle, .postgres }) |d| {
        if (!d.built()) continue;
        var c: Conn = undefined;
        try c.open();
        defer c.close();
        main_mod.setDialect(c.db, d);
        try c.exec("CREATE TABLE t (a int, b int, c int); INSERT INTO t VALUES (1, 2, 3); CREATE VIEW v AS SELECT a, b, 'c' AS s FROM t");
        // Not a view that reads the name of the column as a string.
        try std.testing.expectError(error.ExecFailed, c.exec("ALTER TABLE t DROP COLUMN b"));
        try c.exec("ALTER TABLE t DROP COLUMN c");
        try c.expectRows("SELECT * FROM v", "1|2|c\n");
    }
}
