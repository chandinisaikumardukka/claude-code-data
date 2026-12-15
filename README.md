The problem shows up over time rather than on day one, so the clearest way to see it is to follow one project through a few months.

The setup

There are two models:

dim_customers: a table model, rebuilt fully on every run
fct_orders: an incremental model, created once, then new rows merged in on each run

On day 1, the YAML (your data contract) says:

yaml
dim_customers:   customer_id  → primary key  (pk_dim_customers)
fct_orders:      order_id     → primary key  (pk_fct_orders)

There's no foreign key yet.

Today's behavior, step by step
Day 1: first dbt build
dbt creates dim_customers and adds pk_dim_customers.
dbt creates fct_orders and adds pk_fct_orders.

SHOW CREATE TABLE fct_orders in Databricks shows the PK. The table matches the YAML, so everything is fine at this point.

Day 30: someone changes the YAML

A developer updates the contract:

Adds a foreign key: fct_orders.customer_id → dim_customers.customer_id (fk_fct_orders_customer).
Changes the PK of fct_orders from order_id to (order_id, line_no), because orders now have lines.

They merge the PR and the nightly dbt build runs:

dim_customers is a table model, so it's recreated and gets its constraints again.
fct_orders is incremental. dbt doesn't recreate it; it only merges new rows into the existing table. dbt applies constraints only when it creates a table, so:
❌ The new FK is never added.
❌ The PK stays on order_id alone.
The build succeeds with no error or warning.

Now the YAML says one thing and the table says another, and nobody knows.

	YAML (contract)	Actual table in Databricks
PK	(order_id, line_no)	order_id
FK to dim_customers	yes	missing
Day 45: someone changes the table by hand

While debugging, an engineer runs ALTER TABLE fct_orders DROP CONSTRAINT pk_fct_orders in a notebook and forgets to put it back. dbt never looks at the table's constraints again, so this goes unnoticed too.

Day 60: someone relies on the metadata
A BI developer or catalog user looks at fct_orders in Unity Catalog to see how it joins to customers. There's no FK and no PK, so the documented model is wrong.
Anything that reads PK/FK metadata (catalog relationship views, BI tools, the optimizer if you use RELY) gets wrong or missing information.
The contract in Git looks complete, but the warehouse doesn't match it.
How you'd fix it today
Option A: full refresh of fct_orders (dbt build --full-refresh). This rebuilds the whole table, which is expensive on a big table and risky if it holds history you can't reload, just to fix metadata.
Option B: write ALTER statements by hand, per table and per environment (dev, QA, prod). This is error-prone, and the next YAML change starts the problem again.

Even then, nothing tells you which tables have drifted. You'd have to compare by hand.

In one sentence: today, constraints are applied once when a table is created, and after that nothing keeps them in line with the YAML.

What your lead wants

He wants a process that runs regularly. Each time, it:

Reads the PK/FK definitions from dbt's manifest.
Reads the constraints that actually exist on each table in Databricks.
Compares the two.
Fixes the differences with ALTER TABLE … ADD / DROP CONSTRAINT.
What "the manifest" is

Every time dbt parses the project, it writes target/manifest.json, a machine-readable copy of all your YAML. The part for fct_orders looks roughly like this:

json
"model.my_project.fct_orders": {
  "constraints": [
    {"type": "foreign_key", "name": "fk_fct_orders_customer",
     "columns": ["customer_id"], "to": "ref('dim_customers')", "to_columns": ["customer_id"]}
  ],
  "columns": {
    "order_id": {"constraints": [{"type": "primary_key", "name": "pk_fct_orders"}]}
  }
}

So the process never needs a hand-kept list of keys; it reads them from the manifest.

Day 30 again, with the process in place

The nightly dbt build runs, and the sync step runs after it (as a post-hook or a scheduled job). It compares:

Constraint	YAML says	Table has	Action
pk_fct_orders	(order_id, line_no)	(order_id)	Different: drop, then add
fk_fct_orders_customer	exists	missing	Missing: add
pk_dim_customers	(customer_id)	(customer_id)	Same: do nothing

It runs:

sql
ALTER TABLE main.analytics.fct_orders DROP CONSTRAINT IF EXISTS pk_fct_orders CASCADE;
ALTER TABLE main.analytics.fct_orders ALTER COLUMN line_no SET NOT NULL;
ALTER TABLE main.analytics.fct_orders ADD CONSTRAINT pk_fct_orders PRIMARY KEY (order_id, line_no);
ALTER TABLE main.analytics.fct_orders ADD CONSTRAINT fk_fct_orders_customer
  FOREIGN KEY (customer_id) REFERENCES main.analytics.dim_customers (customer_id);

The table matches the YAML again, with no full refresh and no manual work.

Day 45 again

The engineer drops the PK by hand. On the next scheduled run the process sees the PK missing and adds it back. Drift fixes itself.

Day 31, the run after the fix

The process compares again, finds everything matching, and does nothing. That's what "run as often as needed" requires: running it repeatedly is harmless.

Today vs. what he wants
	Today	With the POC
New PK/FK added to YAML for an incremental model	Never reaches the table	Added on the next run
PK/FK changed in YAML	Old version stays on the table	Dropped and re-added correctly
Constraint removed from YAML	Stays on the table	Dropped (or reported, if you prefer)
Someone changes the table by hand	Unnoticed	Corrected on the next run
Knowing which tables have drifted	Manual checking	A dry run lists every needed change
Fixing it	Full refresh or hand-written SQL	Automatic

What this is not: it doesn't check whether the data has duplicates or orphan rows. Databricks doesn't enforce PK/FK, so the process manages the definitions on the table, not the data. Data checks remain the job of dbt tests (or the guards in the deck).

The POC, step by step
Set up two test models: a table and an incremental model, with a PK, an FK and named constraints in YAML (the example_constraints.yml I sent).
Add the sync macro (constraint_sync.sql) and the post-hook.
Demo 1, first build: constraints appear; show it with SHOW CREATE TABLE.
Demo 2, YAML change: add an FK and change the PK, rebuild, and show that today's dbt doesn't apply them while the sync does.
Demo 3, manual drift: drop a constraint by hand, run dbt run-operation sync_all_constraints, and show it come back.
Demo 4, dry run: show the CI-style report of planned changes.
Demo 5, nothing to do: run again and show "in sync", proving reruns are harmless.

If that matches what you need, we can start building the POC from step 1. Tell me your catalog/schema names and whether you'll run it as a post-hook, a scheduled job or both, and I'll tailor the files.

How to run it: post-hook in every build, a scheduled job, or both? (I'd suggest both, plus a dry run in CI.)

tell me what is the best approach, don't confine to only these options I want the best approach what do you think is the best?

My recommendation is a combination of three things, and it isn't quite the per-model post-hook I suggested earlier:

An on-run-end hook runs the sync once, at the end of every dbt build.
A scheduled reconciliation job catches drift from outside dbt.
A CI check validates the contract and shows the planned changes on every PR.

Here's why each one, and why I'd drop the per-model post-hook.

What the process needs to do well
Act quickly: when a build changes the YAML or creates a table, its constraints should be right as soon as that build finishes.
Fix drift from outside dbt: manual ALTERs, or tables nobody has rebuilt lately.
Get the order right: a parent's PK has to exist before a child's FK can point to it. Dropping a PK with CASCADE also removes the FKs in other tables that point to it, and those have to be put back.
Stay off the critical path: a metadata problem shouldn't fail a data load, and the sync shouldn't slow every model down.
Catch mistakes before merge: an unnamed constraint, an FK pointing at a table with no PK, a misspelled column.
The options compared
Approach	Acts quickly	Fixes outside drift	Correct order	Off the critical path	Catches mistakes before merge
Post-hook on each model	✅	❌	⚠️ Weak	❌	❌
on-run-end hook (once per build)	✅	❌	✅	✅	❌
Scheduled job only	❌ Lags until the job runs	✅	✅	✅	❌
CI dry run / lint only	❌	❌	n/a	✅	✅
Separate Python tool reading manifest.json	depends	✅	✅	✅	✅
dbt's own constraints at create time	Only on create	❌	✅	✅	❌

No single row covers everything, which is why the answer is a combination.

Why not the per-model post-hook

I suggested it earlier; on reflection it's the weakest choice:

It runs for every model. Each run queries information_schema and table properties per model, which adds seconds to each model across the whole DAG.
Ordering breaks with cascades. If dim_customers' PK changes, the cascade drops fct_orders' FK. If fct_orders isn't part of that build, nothing puts the FK back.
A sync failure becomes a model failure. A metadata problem would stop the data load and skip downstream models.
Its timing is uncertain with the new materializations. With the v2 flag (staging table, then rename), we'd need to confirm the hook runs after the rename.
The recommended design
1. on-run-end hook: the main path

It runs once, after all models in the build have finished. dbt passes it the list of what ran (results), so it:

syncs only the table and incremental models that built successfully in this run;
also syncs FK children of any table whose PK it changed, even if those children weren't in the build, which fixes the cascade problem;
runs in two passes, all PKs and CHECKs first and then all FKs, so the order is always correct;
only logs if the sync fails. Data loads aren't failed by a metadata problem, but the failure stays visible in logs and alerts.
yaml
# dbt_project.yml
on-run-end:
  - "{{ sync_constraints_for_run(results) }}"

This covers new tables, full refreshes and YAML changes, right when they happen.

2. Scheduled reconciliation job: the safety net

A Databricks Job runs dbt run-operation sync_all_constraints across the whole project, daily or weekly. It:

fixes manual changes and drift on tables that weren't rebuilt;
doubles as an audit. If this job has to change anything, something changed outside dbt, so send an alert ("drift detected on fct_orders: pk_fct_orders re-added").
For the first few weeks, run it in report-only mode (dry run) so you see what it would change before letting it act.
3. CI check on every PR: catch problems before merge

Two steps:

Contract lint fails the PR if the YAML is invalid: a PK/FK/CHECK without a name, an FK pointing at a model with no PK, an FK or PK column that doesn't exist, or a model with PK/FK constraints but no data_type on its columns.
Plan (dry run) runs the sync in dry-run mode against prod (with read-only access) and posts the ALTER statements it would run in the PR, so reviewers see the effect of a contract change, like a Terraform plan.
4. Settings policy
Constraints not in the YAML: report them at first, and switch to dropping them once the team trusts the process. Dropping constraints someone else added is the one risky action here.
Names are mandatory, enforced by the CI lint. Without them the sync would drop and re-add constraints on every run.
Should it be dbt macros or a separate Python tool?

A Python script that reads target/manifest.json and uses the Databricks SQL connector is a valid alternative. It's easier to unit-test and can be faster on large projects. But it adds a second codebase and its own credentials, and your lead explicitly suggested a hook using the manifest. For the POC, dbt macros are the better fit: they use dbt's own connection and the same commands the team already runs. If the project grows to hundreds of tables, moving the logic into a Python package is easy, because it's the same algorithm.

What this means for the POC

The core logic I already gave you stays the same: read the YAML, read the table, compare, then ALTER. The changes are:

Add the sync_constraints_for_run(results) macro for on-run-end, including the FK-children handling and log-only error handling. It replaces the per-model post-hook.
Add a report-only mode for unmanaged constraints and a clear "drift detected" summary line, so the scheduled job can raise alerts.
Add a lint_constraint_contracts macro for CI.
Change the snippets to show the three ways of running it.

Want me to build that version now?

i think Separate Python tool reading manifest.jsonoption suites for everything except the first one (acts quickly) what do you mean it depends explain me clearly

"It depends" means: a separate Python tool acts quickly only if something runs it straight after every dbt build. It isn't part of dbt, so dbt won't run it for you. Whether it acts quickly depends entirely on how you wire it up.

Why the on-run-end hook is always quick, but Python isn't

An on-run-end hook lives inside the dbt project. Wherever dbt build runs (the nightly job, a CI pipeline, a developer's laptop, the dbt Cloud IDE), the hook runs at the end automatically. Nobody has to remember it.

A Python tool lives outside dbt. It's a separate program. It runs only when:

a pipeline step calls it, or
a schedule triggers it, or
someone runs it by hand.

So its timing depends on where you place it.

Three ways to wire it, three different results

Scenario A: on its own schedule (e.g. every night at 2 AM)

00:30  dbt build        → fct_orders gets a new FK in YAML; table doesn't have it
...    (table is wrong for ~1.5 hours)
02:00  python sync      → FK added

❌ Not quick. The table is wrong between the build and the sync. If the build happens in the morning, it's wrong all day.

Scenario B: chained in the same job, as the step after dbt build

Databricks Job
  Task 1: dbt build
  Task 2: python sync   (depends on Task 1)

✅ Quick. It runs seconds after the build finishes, the same as on-run-end.

Scenario C: someone runs dbt build outside that job (a hotfix from a laptop, a manual run in the IDE, a different job that builds a subset)

dbt build --select fct_orders   ← run by hand
(no Task 2: Python sync never runs)

❌ Not quick. The table stays wrong until the next scheduled sync. on-run-end would have covered this case automatically.

Where dbt runs	on-run-end hook	Python tool
Main production job	✅ Immediate	✅ Immediate, if added as the next task
Manual run / hotfix / other job	✅ Immediate	❌ Waits for the next scheduled sync
Developer laptop (dev)	✅ Immediate	❌ Only if they remember to run it
Two practical things to watch with the Python approach

1. The script needs the manifest from the same run.
manifest.json is written to dbt's target/ folder. In a Databricks Job, Task 2 runs separately and may not see Task 1's files. Make dbt write its artifacts somewhere shared, for example:

dbt build --target-path /Volumes/main/ops/dbt_artifacts/target

Then the Python task reads manifest.json (the contract) and run_results.json (which models built) from there.

2. "Which models just built?" comes from run_results.json, the Python equivalent of results in the on-run-end hook. The script syncs those models plus the FK children of any PK it changes.

A way to make Python quick everywhere

Instead of running dbt build directly, run it through the Python tool. dbt has a programmatic API (dbtRunner, dbt-core 1.5+):

python
# sync_build.py
from dbt.cli.main import dbtRunner

res = dbtRunner().invoke(["build", *sys.argv[1:]])
manifest = ...   # read target/manifest.json
sync_constraints(manifest, models_built=res.result)

Then the team, the jobs and CI all run python sync_build.py --select ... instead of dbt build --select .... The sync happens right after every build, wherever it runs. The cost is one convention: people must use the wrapper, not plain dbt build. If someone runs plain dbt build, you're back to Scenario C, and the scheduled reconciliation catches it later.

What this means for your choice

If you prefer the Python tool, and its strengths are real (unit-testable, faster at scale, independent of dbt's Jinja), this setup covers everything:

Production job: Task 1 dbt build with --target-path pointing at a shared Volume, then Task 2 python sync for the models in run_results.json plus FK children. This is quick for normal runs.
Scheduled reconciliation (daily): python sync --all, report-only at first, alerting on drift. This catches Scenario C and manual changes.
CI on each PR: dbt parse, then python sync --lint --plan to validate the contract and post the planned ALTERs.
Optional: the sync_build.py wrapper, if you want immediate syncs even for manual runs.

The only real gap compared with on-run-end is manual or ad-hoc builds. They're synced at the next scheduled run (or immediately, if people use the wrapper).

If you want to go this route, I can build the Python POC: one script with --run-results, --all, --plan and --lint modes, reading manifest.json and talking to Databricks through the SQL connector.

I got a question, so this is not about enforcing the constraints I mean checking whether the data is following or not it is more about maintaining the constraints upto date. Is my understanding correct?

Checking how constraints sync, not the data itself.

Yes, that's right. Your lead's task is to keep the constraint definitions on the tables up to date with the YAML. It's about the table's metadata, not about checking whether the data follows those rules.

What it does: makes sure each Databricks table has exactly the PK, FK (and possibly CHECK) constraints the data contract declares. It adds missing ones, fixes changed ones and removes outdated ones.
What it doesn't do: look at the rows. If fct_orders has duplicate order_ids or orphan customer_ids, the sync won't notice. Databricks doesn't enforce PK and FK, so it lets you declare them even when the data breaks them.

Two things are worth knowing, though, because data and definitions still interact:

CHECK and NOT NULL are different. If the sync adds a CHECK constraint or sets a column to NOT NULL, Databricks checks every existing row first and refuses the change if any row breaks it. So if you include those in scope, a sync step can fail because of bad data. That's a reason to start with PK and FK only, which is what your lead mentioned.
A declared PK/FK is a promise about the data. Nothing verifies that promise. If you use the RELY option, Databricks' optimizer trusts the keys to rewrite queries, and wrong keys can produce wrong query results. Even without RELY, BI and catalog users will assume the keys are true. So you still want something that checks the data: the dbt unique, not_null and relationships tests you probably already run, or the guards from the deck if you want bad data blocked.

The two jobs fit together like this:

Job	Question it answers	Tool
Constraint sync (your lead's POC)	Does the table declare the right keys?	The sync process
Data quality	Does the data actually follow those keys?	dbt tests (or the guards)

Your POC is the first row. When you present it, it's worth saying that the second row is still covered by dbt tests, because that question is likely to come up.
