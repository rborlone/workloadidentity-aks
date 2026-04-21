using Microsoft.Data.SqlClient;
using Azure.Identity;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;

var builder = WebApplication.CreateBuilder(args);

// Configuration
var config = new ConfigurationBuilder()
    .AddEnvironmentVariables()
    .AddJsonFile("appsettings.json", optional: true)
    .Build();

// Register services
builder.Services.AddSingleton<IConfiguration>(config);
builder.Services.AddScoped<DatabaseService>();
builder.Services.AddControllers();

var app = builder.Build();

// Health check endpoint
app.MapGet("/health", () => Results.Ok(new { status = "healthy" }));

// Test database connection endpoint
app.MapGet("/db-test", async (DatabaseService dbService) =>
{
    try
    {
        var result = await dbService.TestConnectionAsync();
        return Results.Ok(new { message = "Database connection successful", data = result });
    }
    catch (Exception ex)
    {
        return Results.Problem($"Database connection failed: {ex.Message}", statusCode: 500);
    }
});

// Sample data endpoint
app.MapGet("/data", async (DatabaseService dbService) =>
{
    try
    {
        var data = await dbService.GetDataAsync();
        return Results.Ok(data);
    }
    catch (Exception ex)
    {
        return Results.Problem($"Failed to retrieve data: {ex.Message}", statusCode: 500);
    }
});

app.MapControllers();

// Test connection on startup
try
{
    using (var scope = app.Services.CreateScope())
    {
        var dbService = scope.ServiceProvider.GetRequiredService<DatabaseService>();
        var result = await dbService.TestConnectionAsync();
        Console.WriteLine($"✓ Database connection test successful: {result}");
    }
}
catch (Exception ex)
{
    Console.WriteLine($"✗ Database connection test failed: {ex.Message}");
    // Continue anyway to allow debugging
}

app.Run();
