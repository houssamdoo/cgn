# ================== Étape 1 : BUILD (image SDK, ~900 Mo) ==================
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src

# On copie d'abord le .csproj seul -> le "restore" est mis en cache
# tant que les dépendances ne changent pas
COPY Backend.csproj .
RUN dotnet restore

# Puis le reste du code source
COPY . .
RUN dotnet publish -c Release -o /app/publish --no-restore /p:UseAppHost=false

# ================== Étape 2 : RUNTIME (image ASP.NET, ~220 Mo) ==================
FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app

ENV ASPNETCORE_HTTP_PORTS=8080
EXPOSE 8080

COPY --from=build /app/publish .

# Utilisateur non-root fourni par l'image Microsoft
USER $APP_UID

ENTRYPOINT ["dotnet", "Backend.dll"]
