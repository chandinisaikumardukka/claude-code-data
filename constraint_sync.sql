{#-
  constraint_sync.sql  -  POC: keep Databricks table constraints in line with the dbt data contract

  Source of truth: the constraints declared in model YAML (read from the dbt graph = the manifest).
  For each table / incremental model in scope it reconciles PRIMARY KEY, FOREIGN KEY and CHECK constraints:
    - declared in YAML, missing on the table    -> ADD CONSTRAINT
    - declared in YAML, different on the table  -> DROP CONSTRAINT + ADD CONSTRAINT
    - on the table, not declared in YAML        -> reported (dropped only if constraint_sync_drop_unmanaged is true)
    - identical                                 -> nothing (safe to run as often as needed)
  It changes constraint DEFINITIONS only. It never reads or checks the data.

  Entry point for this POC (dbt_project.yml):
      on-run-end:
        - "{{ sync_constraints_for_run(results) }}"
  Runs once, after every dbt build / run, for the models that built successfully in that run,
  plus any model whose foreign key points at one of them.

  Also available (for the later scheduled job / CI steps):
      dbt run-operation sync_all_constraints
      dbt run-operation sync_all_constraints --args '{models: "fct_orders,dim_customers"}'

  Vars (dbt_project.yml or --vars):
      constraint_sync_enabled        default true              false = the hook does nothing
      constraint_sync_dry_run        default false             true  = log the ALTER statements, change nothing
      constraint_sync_drop_unmanaged default false             true  = drop PK/FK/CHECK constraints the YAML doesn't declare
      constraint_sync_tag            default 'constraint_sync' only models with this tag are synced ('' = every model)

  Rules for the YAML:
      - give every primary_key, foreign_key and check constraint an explicit `name:`
      - foreign keys use `to:` and `to_columns:`
  Requirements: Unity Catalog + Delta tables, dbt-core / dbt-databricks 1.9+.
  POC limitation: a foreign key whose parent table is in another catalog is not detected on the table.
-#}


{# ================================================================ entry points #}

{% macro sync_constraints_for_run(results) %}
  {#- on-run-end entry point. Returns no SQL, so dbt has nothing left to execute after it. -#}
  {% if not execute or not var('constraint_sync_enabled', true) %}{{ return('') }}{% endif %}

  {% set built = [] %}
  {% for res in results %}
    {% if res.node.resource_type == 'model' and res.status == 'success' %}
      {% set node = graph.nodes.get(res.node.unique_id) %}
      {% if node is not none and cs_in_scope(node) %}
        {% do built.append(res.node.unique_id) %}
      {% endif %}
    {% endif %}
  {% endfor %}

  {% if built | length == 0 %}
    {% do log('constraint_sync: no models in scope were built in this run; nothing to check', info=true) %}
    {{ return('') }}
  {% endif %}

  {% do cs_run(cs_with_fk_children(built), 'on-run-end') %}
  {{ return('') }}
{% endmacro %}


{% macro sync_all_constraints(models=none) %}
  {#- dbt run-operation entry point: every model in scope, or the comma-separated list in `models`. -#}
  {% if not execute %}{{ return('') }}{% endif %}
  {% set wanted = [] %}
  {% if models %}
    {% for m in (models.split(',') if models is string else models) %}{% do wanted.append(m | trim) %}{% endfor %}
  {% endif %}
  {% set ids = [] %}
  {% for uid, node in graph.nodes.items() %}
    {% if cs_in_scope(node) and (wanted | length == 0 or node.name in wanted) %}
      {% do ids.append(uid) %}
    {% endif %}
  {% endfor %}
  {% do cs_run(ids, 'run-operation') %}
{% endmacro %}


{# ================================================================ orchestration #}

{% macro cs_in_scope(node) %}
  {% set tag = var('constraint_sync_tag', 'constraint_sync') %}
  {{ return(node.resource_type == 'model'
            and node.config.materialized in ['table', 'incremental']
            and (not tag or tag in (node.tags or []))) }}
{% endmacro %}


{% macro cs_key(parts) %}
  {{ return(parts['catalog'] ~ '.' ~ parts['schema'] ~ '.' ~ parts['table']) }}
{% endmacro %}


{% macro cs_with_fk_children(ids) %}
  {#- The models built in this run, plus every in-scope model with a foreign key pointing at one of them. -#}
  {% set parents = [] %}
  {% set out = [] %}
  {% for uid in ids %}
    {% set n = graph.nodes[uid] %}
    {% do parents.append(cs_key({'catalog': cs_norm(n.database), 'schema': cs_norm(n.schema), 'table': cs_norm(n.alias or n.name)})) %}
    {% do out.append(uid) %}
  {% endfor %}
  {% for uid, n in graph.nodes.items() %}
    {% if uid not in out and cs_in_scope(n) %}
      {% for name, d in cs_desired(n).items() %}
        {% if d['type'] == 'FOREIGN KEY' and cs_key(d['ref']) in parents and uid not in out %}
          {% do out.append(uid) %}
          {% do log('constraint_sync: also checking ' ~ n.name ~ ' (its foreign key ' ~ name ~ ' points at a model built in this run)', info=true) %}
        {% endif %}
      {% endfor %}
    {% endif %}
  {% endfor %}
  {{ return(out) }}
{% endmacro %}


{% macro cs_run(ids, label) %}
  {% set dry = var('constraint_sync_dry_run', false) %}
  {% set targets = [] %}
  {% for uid in ids %}
    {% set node = graph.nodes[uid] %}
    {% set rel = adapter.get_relation(database=node.database, schema=node.schema, identifier=node.alias) %}
    {% if rel is none %}
      {% do log('constraint_sync: skip ' ~ node.name ~ ' (table does not exist yet)', info=true) %}
    {% else %}
      {% do targets.append([node, rel]) %}
    {% endif %}
  {% endfor %}

  {#- Pass 1: drops, primary keys and checks on every table. Pass 2: foreign keys,
      so each foreign key is added only after its parent's primary key exists. -#}
  {% set ns = namespace(changes=0) %}
  {% for t in targets %}{% set ns.changes = ns.changes + cs_sync(t[0], t[1], 'drop_and_add') %}{% endfor %}
  {% for t in targets %}{% set ns.changes = ns.changes + cs_sync(t[0], t[1], 'fk') %}{% endfor %}

  {% do log('constraint_sync (' ~ label ~ '): ' ~ (targets | length) ~ ' table(s) checked, '
            ~ ns.changes ~ ' change(s) ' ~ ('planned (DRY RUN, nothing changed)' if dry else 'applied')
            ~ ('' if ns.changes > 0 else ' - all in sync'), info=true) %}
{% endmacro %}


{# ================================================================ one table #}

{% macro cs_sync(node, rel, phase) %}
  {#- Returns the number of statements it ran (or would run in a dry run). -#}
  {% set dry = var('constraint_sync_dry_run', false) %}
  {% set drop_unmanaged = var('constraint_sync_drop_unmanaged', false) %}
  {% set desired = cs_desired(node) %}
  {% set actual = cs_actual(rel) %}
  {% set stmts = [] %}
  {% set dropped = [] %}

  {% if phase == 'drop_and_add' %}
    {#- 1. DROP: foreign keys first, then checks, then the primary key.
           CASCADE on a primary key also drops foreign keys in other tables that point at it;
           pass 2 adds those back for every child that is in this run. -#}
    {% for ctype in ['FOREIGN KEY', 'CHECK', 'PRIMARY KEY'] %}
      {% for name, a in actual.items() %}
        {% if a['type'] == ctype %}
          {% set d = desired.get(name) %}
          {% if d is none and not drop_unmanaged %}
            {% do log('constraint_sync [' ~ rel ~ ']: ' ~ ctype ~ ' ' ~ name ~ ' is on the table but not in the YAML - left in place (set constraint_sync_drop_unmanaged: true to drop it)', info=true) %}
          {% elif d is none or not cs_same(d, a) %}
            {% do stmts.append('alter table ' ~ rel ~ ' drop constraint if exists ' ~ adapter.quote(name)
                               ~ (' cascade' if ctype == 'PRIMARY KEY' else '')) %}
            {% do dropped.append(name) %}
          {% endif %}
        {% endif %}
      {% endfor %}
    {% endfor %}

    {#- 2. ADD the primary key. Its columns must be NOT NULL first. -#}
    {% for name, d in desired.items() %}
      {% if d['type'] == 'PRIMARY KEY' and (name not in actual or name in dropped) %}
        {% for col in d['columns'] %}
          {% do stmts.append('alter table ' ~ rel ~ ' alter column ' ~ adapter.quote(col) ~ ' set not null') %}
        {% endfor %}
        {% do stmts.append('alter table ' ~ rel ~ ' add constraint ' ~ adapter.quote(name)
                           ~ ' primary key (' ~ cs_cols(d['columns']) ~ ')'
                           ~ ((' ' ~ d['options']) if d['options'] else '')) %}
      {% endif %}
    {% endfor %}

    {#- 3. ADD checks. Databricks checks the existing rows first and refuses if any row breaks the rule. -#}
    {% for name, d in desired.items() %}
      {% if d['type'] == 'CHECK' and (name not in actual or name in dropped) %}
        {% do stmts.append('alter table ' ~ rel ~ ' add constraint ' ~ adapter.quote(name)
                           ~ ' check (' ~ d['expression'] ~ ')') %}
      {% endif %}
    {% endfor %}
  {% endif %}

  {% if phase == 'fk' %}
    {#- 4. ADD foreign keys (actual state is read again, so FKs dropped in pass 1 or by a cascade are added back). -#}
    {% for name, d in desired.items() %}
      {% if d['type'] == 'FOREIGN KEY' and (name not in actual or not cs_same(d, actual[name])) %}
        {% set r = d['ref'] %}
        {% set target = adapter.quote(r['catalog']) ~ '.' ~ adapter.quote(r['schema']) ~ '.' ~ adapter.quote(r['table']) %}
        {% do stmts.append('alter table ' ~ rel ~ ' add constraint ' ~ adapter.quote(name)
                           ~ ' foreign key (' ~ cs_cols(d['columns']) ~ ') references ' ~ target
                           ~ ((' (' ~ cs_cols(d['ref_columns']) ~ ')') if d['ref_columns'] else '')
                           ~ ((' ' ~ d['options']) if d['options'] else '')) %}
      {% endif %}
    {% endfor %}
  {% endif %}

  {% for s in stmts %}
    {% do log('constraint_sync [' ~ rel ~ ']' ~ (' DRY RUN' if dry else '') ~ ': ' ~ s, info=true) %}
    {% if not dry %}{% do run_query(s) %}{% endif %}
  {% endfor %}
  {{ return(stmts | length) }}
{% endmacro %}


{# ================================================================ desired state: from the YAML #}

{% macro cs_desired(node) %}
  {% set tbl = cs_norm(node.alias or node.name) %}
  {% set items = [] %}
  {% for c in node.constraints or [] %}
    {% do items.append([c, c.get('columns') or []]) %}
  {% endfor %}
  {% for col_key, col in (node.columns or {}).items() %}
    {% for c in col.get('constraints') or [] %}
      {% do items.append([c, [col.get('name') or col_key]]) %}
    {% endfor %}
  {% endfor %}

  {% set out = {} %}
  {% for item in items %}
    {% set c = item[0] %}
    {% set ccols = [] %}
    {% for x in item[1] %}{% do ccols.append(cs_norm(x)) %}{% endfor %}
    {% set ctype = c.get('type') %}
    {% set name = '' %}

    {% if ctype == 'primary_key' %}
      {% set name = cs_norm(c.get('name') or ('pk_' ~ tbl)) %}
      {% do out.update({name: {'type': 'PRIMARY KEY', 'columns': ccols, 'options': c.get('expression') or ''}}) %}

    {% elif ctype == 'foreign_key' and c.get('to') %}
      {% set name = cs_norm(c.get('name') or ('fk_' ~ tbl ~ '_' ~ (ccols | join('_')))) %}
      {% set rcols = [] %}
      {% for x in c.get('to_columns') or [] %}{% do rcols.append(cs_norm(x)) %}{% endfor %}
      {% do out.update({name: {'type': 'FOREIGN KEY', 'columns': ccols, 'ref': cs_resolve_to(c.get('to')),
                               'ref_columns': rcols, 'options': c.get('expression') or ''}}) %}

    {% elif ctype == 'check' and c.get('expression') %}
      {% set name = cs_norm(c.get('name') or ('ck_' ~ tbl ~ '_' ~ local_md5(c.get('expression'))[:8])) %}
      {% do out.update({name: {'type': 'CHECK', 'expression': c.get('expression')}}) %}
    {% endif %}

    {% if name and not c.get('name') %}
      {% do log('constraint_sync WARNING [' ~ tbl ~ ']: a ' ~ ctype ~ ' has no name in the YAML; using ' ~ name ~ '. Add name: to avoid drops and re-adds.', info=true) %}
    {% endif %}
  {% endfor %}
  {{ return(out) }}
{% endmacro %}


{% macro cs_resolve_to(to) %}
  {#- Turns a foreign key `to` (ref('x'), source('s','t') or catalog.schema.table) into its parts. -#}
  {% set raw = (to or '') | string | trim %}
  {% if raw.startswith('ref(') %}
    {% set args = raw[4:-1].replace('"', '').replace("'", '').split(',') %}
    {% set target_name = args[-1] | trim %}
    {% for n in graph.nodes.values() %}
      {% if n.resource_type in ['model', 'snapshot', 'seed'] and n.name == target_name %}
        {{ return({'catalog': cs_norm(n.database), 'schema': cs_norm(n.schema), 'table': cs_norm(n.alias or n.name)}) }}
      {% endif %}
    {% endfor %}
  {% elif raw.startswith('source(') %}
    {% set args = raw[7:-1].replace('"', '').replace("'", '').split(',') %}
    {% for s in graph.sources.values() %}
      {% if s.source_name == (args[0] | trim) and s.name == (args[1] | trim) %}
        {{ return({'catalog': cs_norm(s.database), 'schema': cs_norm(s.schema), 'table': cs_norm(s.identifier or s.name)}) }}
      {% endif %}
    {% endfor %}
  {% else %}
    {% set parts = cs_norm(raw).split('.') %}
    {% if parts | length == 3 %}
      {{ return({'catalog': parts[0], 'schema': parts[1], 'table': parts[2]}) }}
    {% endif %}
  {% endif %}
  {{ exceptions.raise_compiler_error("constraint_sync: cannot resolve foreign key target '" ~ raw ~ "'") }}
{% endmacro %}


{# ================================================================ actual state: from Databricks #}

{% macro cs_actual(rel) %}
  {% set cat = cs_norm(rel.database) %}
  {% set sch = cs_norm(rel.schema) %}
  {% set tbl = cs_norm(rel.identifier) %}
  {% set isch = adapter.quote(cat) ~ '.information_schema' %}

  {% set sql %}
    select lower(tc.constraint_name)  as name,
           tc.constraint_type         as ctype,
           lower(kcu.column_name)     as col,
           kcu.ordinal_position       as pos,
           lower(rtc.table_catalog)   as ref_catalog,
           lower(rtc.table_schema)    as ref_schema,
           lower(rtc.table_name)      as ref_table,
           lower(rkcu.column_name)    as ref_col
    from {{ isch }}.table_constraints tc
    join {{ isch }}.key_column_usage kcu
      on  kcu.constraint_catalog = tc.constraint_catalog
      and kcu.constraint_schema  = tc.constraint_schema
      and kcu.constraint_name    = tc.constraint_name
      and kcu.table_name         = tc.table_name
    left join {{ isch }}.referential_constraints rc
      on  rc.constraint_catalog  = tc.constraint_catalog
      and rc.constraint_schema   = tc.constraint_schema
      and rc.constraint_name     = tc.constraint_name
    left join {{ isch }}.table_constraints rtc
      on  rtc.constraint_catalog = rc.unique_constraint_catalog
      and rtc.constraint_schema  = rc.unique_constraint_schema
      and rtc.constraint_name    = rc.unique_constraint_name
    left join {{ isch }}.key_column_usage rkcu
      on  rkcu.constraint_catalog = rc.unique_constraint_catalog
      and rkcu.constraint_schema  = rc.unique_constraint_schema
      and rkcu.constraint_name    = rc.unique_constraint_name
      and rkcu.ordinal_position   = kcu.position_in_unique_constraint
    where lower(tc.table_catalog) = '{{ cat }}'
      and lower(tc.table_schema)  = '{{ sch }}'
      and lower(tc.table_name)    = '{{ tbl }}'
      and tc.constraint_type in ('PRIMARY KEY', 'FOREIGN KEY')
    order by name, pos
  {% endset %}

  {% set out = {} %}
  {% for r in run_query(sql).rows %}
    {% if r['name'] not in out %}
      {% do out.update({r['name']: {'type': r['ctype'], 'columns': [], 'ref': none, 'ref_columns': []}}) %}
      {% if r['ctype'] == 'FOREIGN KEY' %}
        {% do out[r['name']].update({'ref': {'catalog': r['ref_catalog'], 'schema': r['ref_schema'], 'table': r['ref_table']}}) %}
      {% endif %}
    {% endif %}
    {% do out[r['name']]['columns'].append(r['col']) %}
    {% if r['ref_col'] %}{% do out[r['name']]['ref_columns'].append(r['ref_col']) %}{% endif %}
  {% endfor %}

  {#- CHECK constraints are stored as Delta table properties: delta.constraints.<name> = <expression> -#}
  {% for r in run_query('show tblproperties ' ~ rel).rows %}
    {% if (r[0] | string).startswith('delta.constraints.') %}
      {% do out.update({cs_norm(r[0][18:]): {'type': 'CHECK', 'expression': r[1]}}) %}
    {% endif %}
  {% endfor %}
  {{ return(out) }}
{% endmacro %}


{# ================================================================ helpers #}

{% macro cs_same(d, a) %}
  {% if d['type'] != a['type'] %}{{ return(false) }}{% endif %}
  {% if d['type'] == 'CHECK' %}
    {{ return(cs_norm_expr(d['expression']) == cs_norm_expr(a['expression'])) }}
  {% endif %}
  {% if d['columns'] != a['columns'] %}{{ return(false) }}{% endif %}
  {% if d['type'] == 'FOREIGN KEY' %}
    {% if d['ref'] != a['ref'] %}{{ return(false) }}{% endif %}
    {% if d['ref_columns'] and d['ref_columns'] != a['ref_columns'] %}{{ return(false) }}{% endif %}
  {% endif %}
  {{ return(true) }}
{% endmacro %}

{% macro cs_norm(s) %}
  {{ return((s or '') | string | replace('`', '') | trim | lower) }}
{% endmacro %}

{% macro cs_norm_expr(s) %}
  {#- Compares CHECK expressions ignoring case, spaces and outer parentheses. -#}
  {% set ns = namespace(e=((s or '') | string | lower).split() | join('')) %}
  {% for i in range(5) %}
    {% if ns.e.startswith('(') and ns.e.endswith(')') %}{% set ns.e = ns.e[1:-1] %}{% endif %}
  {% endfor %}
  {{ return(ns.e) }}
{% endmacro %}

{% macro cs_cols(cols) %}
  {% set q = [] %}
  {% for c in cols %}{% do q.append(adapter.quote(c)) %}{% endfor %}
  {{ return(q | join(', ')) }}
{% endmacro %}
