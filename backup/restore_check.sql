-- The same query is run in "university" and in "university_test".
-- If the results are equal, the data and the structure were restored.
SELECT 'enrollments' AS object, COUNT(*)::text AS value FROM uni.enrollments
UNION ALL SELECT 'attendance', COUNT(*)::text FROM uni.attendance
UNION ALL SELECT 'payments', COUNT(*)::text FROM uni.payments
UNION ALL SELECT 'sum of payments', SUM(amount)::text FROM uni.payments
UNION ALL SELECT 'records in all 20 tables', SUM((xpath('/row/c/text()',
              query_to_xml(format('SELECT COUNT(*) AS c FROM uni.%I', table_name), false, true, '')))[1]::text::bigint)::text
          FROM information_schema.tables WHERE table_schema = 'uni' AND table_type = 'BASE TABLE'
UNION ALL SELECT 'tables', COUNT(*)::text FROM pg_class WHERE relnamespace = 'uni'::regnamespace AND relkind = 'r'
UNION ALL SELECT 'views', COUNT(*)::text FROM pg_class WHERE relnamespace = 'uni'::regnamespace AND relkind = 'v'
UNION ALL SELECT 'indexes', COUNT(*)::text FROM pg_indexes WHERE schemaname = 'uni'
UNION ALL SELECT 'primary keys', COUNT(*)::text FROM pg_constraint WHERE connamespace = 'uni'::regnamespace AND contype = 'p'
UNION ALL SELECT 'foreign keys', COUNT(*)::text FROM pg_constraint WHERE connamespace = 'uni'::regnamespace AND contype = 'f' AND convalidated
UNION ALL SELECT 'CHECK and UNIQUE', COUNT(*)::text FROM pg_constraint WHERE connamespace = 'uni'::regnamespace AND contype IN ('c', 'u')
UNION ALL SELECT 'triggers', COUNT(*)::text FROM pg_trigger WHERE NOT tgisinternal
UNION ALL SELECT 'functions and procedures', COUNT(*)::text FROM pg_proc WHERE pronamespace = 'uni'::regnamespace
UNION ALL SELECT 'data checksum of payments', md5(string_agg(p::text, '|' ORDER BY payment_id)) FROM uni.payments p;
