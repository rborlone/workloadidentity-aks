using Microsoft.Data.SqlClient;
using Azure.Identity;
using Microsoft.Extensions.Configuration;

public class DatabaseService
{
    private readonly string _connectionString;
    private readonly IConfiguration _config;

    public DatabaseService(IConfiguration config)
    {
        _config = config;

        var serverName = _config["AZURE_SQL_SERVER"] ?? throw new InvalidOperationException("AZURE_SQL_SERVER not configured");
        var databaseName = _config["AZURE_SQL_DATABASE"] ?? throw new InvalidOperationException("AZURE_SQL_DATABASE not configured");

        // Connection string sin credenciales - usa Managed Identity via DefaultAzureCredential
        // serverName ya viene con el FQDN completo (ej: sqldbrednegociosdev.database.windows.net)
        _connectionString = $"Server=tcp:{serverName},1433;Initial Catalog={databaseName};Encrypt=true;TrustServerCertificate=false;Connection Timeout=30;";
    }

    public async Task<string> TestConnectionAsync()
    {
        using (var connection = new SqlConnection(_connectionString))
        {
            // DefaultAzureCredential obtiene el token automáticamente
            // Busca en: Environment Variables, Managed Identity, Azure CLI, Visual Studio, etc.
            var token = await new DefaultAzureCredential()
                .GetTokenAsync(new Azure.Core.TokenRequestContext(
                    new[] { "https://database.windows.net/.default" }));

            connection.AccessToken = token.Token;

            await connection.OpenAsync();

            using (var command = connection.CreateCommand())
            {
                command.CommandText = "SELECT GETDATE() as CurrentTime";
                var result = await command.ExecuteScalarAsync();
                return result?.ToString() ?? "No result";
            }
        }
    }

    public async Task<List<string>> GetDataAsync()
    {
        var results = new List<string>();

        using (var connection = new SqlConnection(_connectionString))
        {
            var token = await new DefaultAzureCredential()
                .GetTokenAsync(new Azure.Core.TokenRequestContext(
                    new[] { "https://database.windows.net/.default" }));

            connection.AccessToken = token.Token;

            await connection.OpenAsync();

            using (var command = connection.CreateCommand())
            {
                // Ejemplo: consultamos información del servidor
                command.CommandText = @"
                    SELECT
                        @@SERVERNAME as ServerName,
                        DB_NAME() as DatabaseName,
                        GETDATE() as CurrentTime,
                        SYSTEM_USER as CurrentUser
                ";

                using (var reader = await command.ExecuteReaderAsync())
                {
                    while (await reader.ReadAsync())
                    {
                        results.Add($"Server: {reader["ServerName"]}");
                        results.Add($"Database: {reader["DatabaseName"]}");
                        results.Add($"Time: {reader["CurrentTime"]}");
                        results.Add($"User: {reader["CurrentUser"]}");
                    }
                }
            }
        }

        return results;
    }
}
