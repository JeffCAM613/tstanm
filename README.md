# KTP Payment Factory — Data Anonymization

Anonymizes client-identifying data in the KTP Payment Factory Oracle databases so a copy of a
production instance can be used for development, testing and support without exposing real client
information.

> **Never run against production.** This performs mass irreversible `UPDATE`s. It is for a restored
> copy only.

---

## What's here

| Folder | What it is |
|---|---|
| **[Anonymization/](Anonymization/)** | **The tool. Start here.** OP (`op/`) and EPF (`epf/`, the `OPPAYMENTS` schema), inventory-driven, on Windows and Linux. |
| [Old Scripts/](Old%20Scripts/) | The previous generation (v3 OP and EPF scripts), kept unchanged for comparison |

OP runs first. EPF runs after it, on the same copy: it reads what OP replaced.

---

## Start with these

| Read | For |
|---|---|
| [OP user guide](Anonymization/docs/OP_Anonymization_User_Guide.md) | Running OP: configuration, the run, its report |
| [OP technical guide](Anonymization/docs/OP_Anonymization_Technical_Guide.md) | How OP's engine, inventory and verification work |
| [EPF user guide](Anonymization/docs/EPF_Anonymization_User_Guide.md) | Running EPF, after OP, and settling what a run left for review |
| [EPF technical guide](Anonymization/docs/EPF_Anonymization_Technical_Guide.md) | How EPF's parts, inventory and verification work |
| [EPF](Anonymization/epf/README.md) | EPF in short: its files, settings and exit codes |
| [Status](Anonymization/unofficial%20docs/00_status.md) | Objectives and where each one stands |
| [History](Anonymization/unofficial%20docs/05_history.md) | How this evolved, and the defects found in v3 |

---

## The idea

Every anonymized column is declared once, in an inventory (`config/inventory_op.csv` for OP,
`config/inventory_epf.csv` for EPF). It drives the engine, the dry run and the verifier, so they
cannot disagree about what gets anonymized.

In v3 the same information lived in three hand-maintained places (the SQL scripts, a scope document,
and the verification script) and had already drifted apart.

---

## Quick start

Windows:

```batch
cd Anonymization
op\run_op_anonymization.bat /dryrun     REM rehearses, changes nothing
op\run_op_anonymization.bat             REM the run
epf\run_epf_anonymization.bat /dryrun   REM then EPF, on the same copy
epf\run_epf_anonymization.bat
```

Linux:

```bash
cd Anonymization
bash op/run_op_anonymization.sh --dryrun
bash op/run_op_anonymization.sh
bash epf/run_epf_anonymization.sh --dryrun
bash epf/run_epf_anonymization.sh
```

Without a configuration file, each run asks for the database and the passwords (masked, never
written down). Each run verifies its own work and ends with its report (`report.html`).

---

## Status

OP has run end to end on several client copies, each verified PASS. EPF is in testing on the same
copies.

---

## A note on the old folders

`Old Scripts/Anonymization_OP/` and `Old Scripts/Anonymization_EPF/` are the previous generation,
kept for comparison. They are unmodified except for one pass that removed a database password and
some internal instance names from usage comments before this repo was made public: both became
generic wording (`op/<password>`, `oppayments/<password>`). Nothing functional changed — all five
edits were in comments and `PROMPT` text.
