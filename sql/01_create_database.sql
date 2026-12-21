-- 01. Create the database
-- Run this file while connected to the "postgres" database.
-- CREATE DATABASE has to be run alone, not together with other commands.

CREATE DATABASE university
    WITH ENCODING = 'UTF8'
    TEMPLATE = template0;

-- Then connect to the new database "university" and run files 02 - 13 in order.
