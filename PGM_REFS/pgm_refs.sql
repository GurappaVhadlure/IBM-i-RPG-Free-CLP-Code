-- ============================================================
-- PGM_REFS - single-script setup, procedure, and example run
--
-- Finds everything a program (or any object DSPPGMREF handles)
-- uses, then recursively everything those objects use, to
-- essentially unlimited depth. Results land in a REFS table.
--
-- This one script does everything, in order:
--   1. Creates PGM_REFS_INIT  - a procedure that (re)creates the
--      REFS and PGM_REFS_VISITED tables in a library you choose.
--      (PGM_REFS_VISITED is how re-runs avoid re-scanning the same
--      object twice - see the comments inside PGM_REFS below.)
--   2. Creates PGM_REFS       - the recursive procedure that does
--      the actual work.
--   3. CALLS PGM_REFS_INIT and then PGM_REFS once, as a working
--      example - running this whole script top to bottom both sets
--      everything up AND gives you a first real result.
--   4. Shows you how to check for errors and see the results.
--
-- HOW TO USE
--   Find every "YOURLIB" / "YOURPGM" below (marked  <<<<<<  ) and
--   change them to a library/program you have access to. Then run
--   the whole script top to bottom - in ACS Run SQL Scripts, with
--   RUNSQLSTM, or in STRSQL.
--
--   The CREATE PROCEDURE statements below land in your session's
--   CURRENT SCHEMA. If you want them in a specific library, run
--   this first:  SET SCHEMA YOURLIB;
--
-- REQUIREMENTS
--   IBM i 7.3/7.4 with the Db2 for i PTF group from Oct 2020 or
--   later, or 7.5+ (needed for the DROP ... IF EXISTS used below).
--
-- NOTE
--   Tested against a live PUB400.COM system (V7R5). Three real SQL PL
--   syntax bugs were found and fixed in the process (see
--   ../pub400_test/README.md): a long table name needing FOR SYSTEM NAME,
--   a plain EXECUTE used with INTO (not valid there - needs a cursor),
--   and string literals used directly in an EXECUTE ... USING list (not
--   valid - needs variables). The recursion/memoization logic itself
--   was confirmed correct: a "diamond" dependency (same object reached
--   via two different callers) is expanded exactly once.
-- ============================================================


-- ------------------------------------------------------------
-- 1. PGM_REFS_INIT - (re)creates the REFS and PGM_REFS_VISITED
--    tables in the library you pass it. Safe to re-run any time
--    you want to wipe out old results and start fresh.
-- ------------------------------------------------------------
CREATE OR REPLACE PROCEDURE PGM_REFS_INIT (
     IN p_RefsLib varchar(128)
    )
    LANGUAGE SQL
    NOT DETERMINISTIC
    MODIFIES SQL DATA
    SET OPTION dbgview = *source, commit = *none
begin
    declare Cmd varchar(2048);

    -- REFS: every caller -> uses edge discovered by DSPPGMREF.
    set Cmd = 'drop table if exists ' concat trim(p_RefsLib) concat '.REFS';
    execute immediate Cmd;

    set Cmd = 'create table ' concat trim(p_RefsLib) concat '.REFS (
         DEPTH          integer
        ,CALLER_LIBRARY VarCHAR(10) NOT NULL
        ,CALLER_NAME    VarCHAR(10) NOT NULL
        ,CALLER_TYPE    VarCHAR(10) NOT NULL
        ,CALLER_TEXT    Varchar(30) NOT NULL
        ,USES_LIBRARY   VarCHAR(10) NOT NULL
        ,USES_NAME      VarCHAR(10) NOT NULL
        ,USES_TYPE      VarCHAR(10) NOT NULL
        ,CONSTRAINT     ' concat trim(p_RefsLib) concat '.refs_pk PRIMARY KEY (
            CALLER_LIBRARY, CALLER_NAME, CALLER_TYPE,
            USES_LIBRARY, USES_NAME, USES_TYPE
        )
    )';
    execute immediate Cmd;

    -- PGM_REFS_VISITED: objects we have already run DSPPGMREF
    -- against in this run, so PGM_REFS never re-scans the same
    -- object twice - see the memoization check in PGM_REFS below.
    set Cmd = 'drop table if exists ' concat trim(p_RefsLib) concat '.PGM_REFS_VISITED';
    execute immediate Cmd;

    -- FOR SYSTEM NAME pins the short (<=10 char) object name Db2 for i
    -- would otherwise auto-generate for this long SQL name. CL commands
    -- (e.g. CPYTOIMPF) need that short name, not the long one, so pin it
    -- to something predictable instead of a generated PGMRE0001-style name.
    set Cmd = 'create table ' concat trim(p_RefsLib) concat '.PGM_REFS_VISITED
        FOR SYSTEM NAME PGMREFV (
         OBJ_LIBRARY    VarCHAR(10) NOT NULL
        ,OBJ_NAME       VarCHAR(10) NOT NULL
        ,OBJ_TYPE       VarCHAR(10) NOT NULL
        ,CONSTRAINT     ' concat trim(p_RefsLib) concat '.pgm_refs_visited_pk
            PRIMARY KEY (OBJ_LIBRARY, OBJ_NAME, OBJ_TYPE)
    )';
    execute immediate Cmd;
end;


-- ------------------------------------------------------------
-- 2. PGM_REFS - the recursive procedure. Runs DSPPGMREF on an
--    object, records what it uses, then calls itself on each of
--    those objects, and so on.
--
--    Parameters:
--      p_INLIB    - library of the object to start from
--      p_INPGM    - name of the object to start from
--      p_INTYPE   - object type, default '*PGM'
--      p_Depth    - starting depth shown in the REFS table, default 0
--      p_RefsLib  - library holding REFS/PGM_REFS_VISITED, default
--                   CURRENT_SCHEMA (run PGM_REFS_INIT there first)
--      p_MaxDepth - recursion depth safety cap, default 999
-- ------------------------------------------------------------
CREATE OR REPLACE PROCEDURE PGM_REFS (
     IN p_INLIB     varCHAR(10)
    ,IN p_INPGM     varCHAR(10)
    ,IN p_INTYPE    varCHAR(10) default '*PGM'
    ,in p_Depth     integer     default(0)
    ,IN p_RefsLib   varCHAR(128) default null
    ,IN p_MaxDepth  integer     default(999)
    )
    LANGUAGE SQL
    NOT DETERMINISTIC
    MODIFIES SQL DATA
    SET OPTION dbgview = *source, commit = *none
begin
    -- Define DSPPGMREF OUTFILE library and file names
    declare WrkLib          varchar(10) default 'QTEMP';
    declare WrkFileOS       varchar(20) default '/WRK' ;
    declare WrkFileSQL      varchar(20) default '.WRK';

    declare sqlstate        char(5);
    declare my_sqlstate     char(5);
    declare no_more_data    char(5) default '02000';
    declare duplicate_key   char(5) default '23505';
    declare error_msg       varchar(30) default ' ';
    -- A literal like '*ERROR' isn't valid directly in an EXECUTE ... USING
    -- argument list in SQL PL - USING needs variables, not literals - so
    -- give it a name here and pass the variable instead (see error_ins_stmt
    -- below).
    declare ErrMarker       varchar(10) default '*ERROR';
    declare Cmd             varchar(2048);
    declare DynSql          varchar(2048);
    declare ref_cursor_txt  varchar(512) default
        'select WHLIB, WHPNAM, WHTEXT, WHLNAM, WHFNAM, WHOTYP
        from ' ;

    -- Effective library for the REFS / PGM_REFS_VISITED tables
    declare RefsLib         varchar(128);
    declare AlreadyVisited  integer default 0;

    -- Our cross ref fields for the REFS file
    declare CALLER_LIBRARY varchar(10);
    declare CALLER_NAME    varchar(10);
    declare CALLER_TYPE    varchar(10);
    declare CALLER_TEXT    varchar(30);
    declare USES_LIBRARY   varchar(10);
    declare USES_NAME      varchar(10);
    declare USES_TYPE      varchar(10);

    declare duplicate_object condition for sqlstate '23505';
    declare QCMDEXC_Failure condition for sqlstate '38501';
    declare ref_cursor cursor for ref_cursor_stmt;
    -- A plain EXECUTE has no INTO clause for host variables in SQL PL
    -- (only "INTO SQL DESCRIPTOR ..." is valid there) - a singleton
    -- SELECT via dynamic SQL needs a cursor instead. See the fetch
    -- below for the memoization check.
    declare check_visited_cursor cursor for check_visited_stmt;

    declare continue handler for duplicate_object
        begin
            set my_sqlstate = duplicate_key;
        end;
    declare continue handler for QCMDEXC_Failure
        begin
            set error_msg = 'DSPPGMREF failed ' concat sqlstate;
        end;

    -- Which library holds REFS / PGM_REFS_VISITED. Run PGM_REFS_INIT
    -- once to create them there. Defaults to CURRENT_SCHEMA so
    -- CALL PGM_REFS(lib, pgm) still works with no extra argument if
    -- you ran PGM_REFS_INIT from that same schema.
    set RefsLib = coalesce(trim(p_RefsLib), current_schema);

    -- Safety valve for very deep or unexpectedly cyclic systems. The
    -- VISITED check below already stops genuine cycles; this is a
    -- second net so we never get near the engine's own SQL PL
    -- recursion limit.
    if p_Depth > p_MaxDepth then
        return;
    end if;

    -- Memoization: have we already expanded this exact object earlier
    -- in this run? Then skip the DSPPGMREF call entirely - there is
    -- nothing new to learn, and this is what makes "diamond" shaped
    -- dependency graphs and genuine cycles cheap and safe instead of
    -- re-running the (slow) DSPPGMREF command on the same object over
    -- and over.
    set DynSql = 'select count(*) from ' concat trim(RefsLib)
        concat '.PGM_REFS_VISITED where OBJ_LIBRARY = ? and OBJ_NAME = ? and OBJ_TYPE = ?';
    prepare check_visited_stmt from DynSql;
    open check_visited_cursor using p_INLIB, p_INPGM, p_INTYPE;
    fetch check_visited_cursor into AlreadyVisited;
    close check_visited_cursor;
    if AlreadyVisited > 0 then
        return;
    end if;

    -- Mark visited *before* we expand, so a cycle that leads back to
    -- this same object stops here instead of recursing forever.
    set DynSql = 'insert into ' concat trim(RefsLib)
        concat '.PGM_REFS_VISITED values (?, ?, ?)';
    prepare mark_visited_stmt from DynSql;
    execute mark_visited_stmt using p_INLIB, p_INPGM, p_INTYPE;

    -- Build pgm refs work file from DSPPGMREF command.
    set WrkFileOS = WrkLib
        concat trim(WrkFileOS)
        concat trim(char(p_Depth));
    set Cmd ='DSPPGMREF PGM('
        concat trim(p_INLIB)
        concat '/' concat trim(p_INPGM) concat ')'
        concat ' OBJTYPE(' concat p_INTYPE CONCAT ')'
        concat ' OUTPUT(*OUTFILE)'
        concat ' OUTFILE(' concat WrkFileOS concat ')'
        ;
    CALL QSYS2.QCMDEXC (Cmd);

    -- If DSPPGMREF failed, build a record showing error
    -- occurred and return.
    if error_msg <> ' ' then
        set DynSql = 'insert into ' concat trim(RefsLib)
            concat '.REFS values (?, ?, ?, ?, ?, ?, ?, ?)';
        prepare error_ins_stmt from DynSql;
        execute error_ins_stmt using
            p_Depth, p_INLIB, p_INPGM, p_INTYPE, error_msg,
            ErrMarker, ErrMarker, ErrMarker;
        set error_msg = ' ';
        return;
    end if;

    -- Open cursor over the outfile from DSPPGMREF
    set WrkFileSQL = WrkLib
        concat trim(WrkFileSQL)
        concat trim(char(p_Depth));
    set ref_cursor_txt = ref_cursor_txt concat WrkFileSQL;
    prepare ref_cursor_stmt from ref_cursor_txt;
    open    ref_cursor;

    set DynSql = 'insert into ' concat trim(RefsLib)
        concat '.REFS values (?, ?, ?, ?, ?, ?, ?, ?)';
    prepare refs_ins_stmt from DynSql;

    -- Read through the records from DSPPGMREF
    Refs_Loop: loop
        fetch   from ref_cursor into
         CALLER_LIBRARY
        ,CALLER_NAME
        ,CALLER_TEXT
        ,USES_LIBRARY
        ,USES_NAME
        ,USES_TYPE
        ;
        if sqlstate = no_more_data then
            leave Refs_Loop;
        end if;

        execute refs_ins_stmt using
             p_Depth
            ,CALLER_LIBRARY
            ,CALLER_NAME
            ,p_INTYPE
            ,CALLER_TEXT
            ,USES_LIBRARY
            ,USES_NAME
            ,USES_TYPE;

            -- If this exact edge already exists don't add again. This
            -- can still happen if DSPPGMREF lists the same used
            -- object more than once for the same caller (e.g. called
            -- from more than one place in the program).
            if my_sqlstate = duplicate_key then
                set my_sqlstate = ' ';
                iterate Refs_Loop;
            end if;
            -- Don't expand IBM stuff further
            if substr(USES_LIBRARY, 1, 1) = 'Q' then
                iterate Refs_Loop;
            end if;
            -- No further expansion if DSPPGMREF doesn't handle object
            if USES_TYPE not in
                ( '*PGM', '*SRVPGM', '*MODULE', '*QRYDFN', '*SQLPKG') then
                iterate Refs_Loop;
            end if;
            -- Recursively expand this object. The memoization check
            -- at the top of this procedure makes it safe to just call
            -- it even if we've already visited USES_LIBRARY/NAME/TYPE
            -- via another path - it will return immediately.
            call pgm_refs(
                USES_LIBRARY, USES_NAME, trim(USES_TYPE), p_Depth+1,
                RefsLib, p_MaxDepth);
    end loop;

    close   ref_cursor;
    set Cmd = 'DLTF FILE(' concat WrkFileOS concat ')';
    CALL QSYS2.QCMDEXC (Cmd);
end;


-- ------------------------------------------------------------
-- 3. EXAMPLE RUN - change YOURLIB / YOURPGM, then run these two
--    statements to set up the tables and do a first scan.
-- ------------------------------------------------------------
call pgm_refs_init('YOURLIB');                                 -- <<<<<< change YOURLIB

call pgm_refs('YOURLIB', 'YOURPGM', '*PGM', 0, 'YOURLIB');      -- <<<<<< change YOURLIB / YOURPGM


-- ------------------------------------------------------------
-- 4. CHECK FOR ERRORS
--    If DSPPGMREF failed on some object, you'll see a row here
--    with USES_LIBRARY = '*ERROR'. CALLER_TEXT holds a short
--    reason (e.g. object not found). A lot of these usually means
--    your library list is missing a library DSPPGMREF needed -
--    check it with DSPLIBL and add what's missing, then re-run
--    step 3.
-- ------------------------------------------------------------
select * from YOURLIB.refs where USES_LIBRARY = '*ERROR';      -- <<<<<< change YOURLIB


-- ------------------------------------------------------------
-- 5. SEE THE RESULTS
--    Every object used, at every depth found.
-- ------------------------------------------------------------
select * from YOURLIB.refs
order by DEPTH, CALLER_LIBRARY, CALLER_NAME, CALLER_TYPE,
         USES_LIBRARY, USES_NAME, USES_TYPE;                   -- <<<<<< change YOURLIB


-- ============================================================
-- MORE EXAMPLES (not run automatically - uncomment/adapt as needed)
-- ============================================================

-- -- Call with named parameters, an explicit starting depth, and a
-- -- recursion-depth safety cap of 50:
-- call pgm_refs(p_inlib => 'YOURLIB', p_inpgm => 'YOURPGM',
--               p_RefsLib => 'YOURLIB', p_depth => 0, p_MaxDepth => 50);

-- -- Start from a *SRVPGM or *MODULE instead of a *PGM:
-- call pgm_refs(p_inlib => 'YOURLIB', p_inpgm => 'YOURSRVPGM',
--               p_INTYPE => '*SRVPGM', p_RefsLib => 'YOURLIB');

-- -- See which objects were expanded at least once this run (one row
-- -- per object, regardless of how many parents reached it):
-- select * from YOURLIB.pgm_refs_visited
-- order by OBJ_LIBRARY, OBJ_NAME, OBJ_TYPE;

-- -- Wipe results and start over, without re-running the CREATE
-- -- PROCEDURE statements above:
-- call pgm_refs_init('YOURLIB');
-- call pgm_refs('YOURLIB', 'YOURPGM', '*PGM', 0, 'YOURLIB');

-- -- Remove everything this script created:
-- drop specific procedure pgm_refs;
-- drop specific procedure pgm_refs_init;
-- drop table if exists YOURLIB.refs;
-- drop table if exists YOURLIB.pgm_refs_visited;
