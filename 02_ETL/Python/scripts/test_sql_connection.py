import pyodbc

connection_string = (
    "DRIVER={ODBC Driver 18 for SQL Server};"
    "SERVER=localhost\\DEPROJECT;"
    "DATABASE=master;"
    "Trusted_Connection=yes;"
    "Encrypt=yes;"
    "TrustServerCertificate=yes;"
)

try:
    connection = pyodbc.connect(connection_string, timeout=10)
    cursor = connection.cursor()

    cursor.execute("""
        SELECT @@VERSION, SYSTEM_USER,
               IS_SRVROLEMEMBER('sysadmin')
    """)

    result = cursor.fetchone()

    print("SQL SERVER CONNECTION: SUCCESS")
    print("SQL Server:", result[0].splitlines()[0])
    print("Login:", result[1])
    print("Sysadmin:", result[2])

    connection.close()

except Exception as error:
    print("SQL SERVER CONNECTION: FAILED")
    print(error)
