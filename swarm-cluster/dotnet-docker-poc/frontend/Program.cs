using Frontend.Services;

var builder = WebApplication.CreateBuilder(args);

// URL du backend : en Docker on utilise le NOM DU SERVICE compose ("backend")
var backendUrl = builder.Configuration["BACKEND_URL"] ?? "http://localhost:5001";

builder.Services.AddRazorPages();
builder.Services.AddHttpClient<ApiClient>(c =>
{
    c.BaseAddress = new Uri(backendUrl.TrimEnd('/') + "/");
    c.Timeout = TimeSpan.FromSeconds(10);
});

var app = builder.Build();

app.Logger.LogInformation("Frontend démarré | BACKEND_URL={Url}", backendUrl);

app.UseStaticFiles();
app.UseRouting();
app.MapRazorPages();
app.MapGet("/health", () => Results.Ok(new { status = "healthy" }));

app.Run();
