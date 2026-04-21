# Build stage
FROM mcr.microsoft.com/dotnet/sdk:8.0 AS build
WORKDIR /src

COPY ["AzureDbApp.csproj", "./"]
RUN dotnet restore "AzureDbApp.csproj"

COPY . .
RUN dotnet build "AzureDbApp.csproj" -c Release -o /app/build

RUN dotnet publish "AzureDbApp.csproj" -c Release -o /app/publish

# Runtime stage
FROM mcr.microsoft.com/dotnet/aspnet:8.0
WORKDIR /app

COPY --from=build /app/publish .

# Crear usuario no-root por seguridad
RUN useradd -m appuser && chown -R appuser:appuser /app
USER appuser

EXPOSE 8080
ENV ASPNETCORE_URLS=http://+:8080

ENTRYPOINT ["dotnet", "AzureDbApp.dll"]
