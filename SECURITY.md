# Security Policy

## Reporting a Vulnerability
If you discover a security issue in this repository, please report it privately via **GitHub Private Vulnerability Reporting** (Repository → Security → Report a vulnerability). Do not open public issues containing credentials, connection strings, or exploitable details.

## Security Design Principles
- **Zero committed secrets:** Credentials, webhook URLs, and SMTP settings are loaded strictly from environment variables (never Git).
- **Windows Authentication default:** Both ETL CLI runners and the Power BI semantic model default to Windows Integrated Authentication; SQL Authentication remains inactive unless explicitly configured outside Git.
- **Database safety gates:** Explicit allow-lists permanently block `DE_FOOD_SOURCE` and system databases (`master`, `model`, `msdb`, `tempdb`). Writes to production-style targets (`DE_FOOD_DW`, `DE_FOOD_CONTROL`) are blocked unless `--allow-production-writes` is explicitly supplied.
- **Safe alerting defaults:** External alert delivery defaults strictly to disabled (`ETL_ALERTS_ENABLED=false`) with secret scrubbing in both structured JSONL ETL logs and alert audit logs.
- **Synthetic data only:** No real customer, supplier, employee, financial, or personal data is stored or generated.
