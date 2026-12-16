using Backend.Data;
using Backend.Models;
using Microsoft.EntityFrameworkCore;
using Npgsql;
using Scalar.AspNetCore;

var builder = WebApplication.CreateBuilder(args);
var cfg = builder.Configuration;   // lit appsettings.json + VARIABLES D'ENVIRONNEMENT

// =====================================================================
// 1. Configuration via variables d'environnement
// =====================================================================
var appName    = cfg["APP_NAME"]    ?? "School API";
var appVersion = cfg["APP_VERSION"] ?? "1.0.0";
var enableDocs = cfg.GetValue<bool>("ENABLE_API_DOCS");
var corsOrigins = (cfg["CORS_ALLOWED_ORIGINS"] ?? "")
    .Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

// Chaîne de connexion : soit ConnectionStrings__Default, soit DB_HOST/DB_PORT/...
string BuildConnectionString()
{
    var explicitCs = cfg.GetConnectionString("Default");
    if (!string.IsNullOrWhiteSpace(explicitCs)) return explicitCs;

    var csb = new NpgsqlConnectionStringBuilder
    {
        Host     = cfg["DB_HOST"] ?? "localhost",
        Port     = cfg.GetValue("DB_PORT", 5432),
        Database = cfg["DB_NAME"] ?? "schooldb",
        Username = cfg["DB_USER"] ?? "postgres",
        Password = cfg["DB_PASSWORD"]
            ?? throw new InvalidOperationException("Variable d'environnement DB_PASSWORD manquante."),
    };
    return csb.ConnectionString;
}

var connectionString = BuildConnectionString();

// =====================================================================
// 2. Services
// =====================================================================
builder.Services.AddDbContext<AppDbContext>(o =>
    o.UseNpgsql(connectionString, npg => npg.EnableRetryOnFailure(5)));

builder.Services.AddCors(o => o.AddDefaultPolicy(p =>
{
    if (corsOrigins.Length > 0) p.WithOrigins(corsOrigins).AllowAnyHeader().AllowAnyMethod();
}));

builder.Services.AddOpenApi();

var app = builder.Build();

app.Logger.LogInformation("{App} v{Version} | env={Env} | db={Host}/{Db}",
    appName, appVersion, app.Environment.EnvironmentName,
    new NpgsqlConnectionStringBuilder(connectionString).Host,
    new NpgsqlConnectionStringBuilder(connectionString).Database);

// =====================================================================
// 3. Middlewares
// =====================================================================
if (enableDocs)
{
    app.MapOpenApi();               // /openapi/v1.json
    app.MapScalarApiReference();    // /scalar  (interface de test)
}
app.UseCors();

// =====================================================================
// 4. Endpoints techniques
// =====================================================================
app.MapGet("/", () => Results.Redirect(enableDocs ? "/scalar" : "/api/info")).ExcludeFromDescription();

app.MapGet("/health", async (AppDbContext db) =>
    await db.Database.CanConnectAsync()
        ? Results.Ok(new { status = "healthy", database = "up" })
        : Results.Json(new { status = "unhealthy", database = "down" }, statusCode: 503))
   .WithTags("System");

app.MapGet("/api/info", (IHostEnvironment env) => Results.Ok(new
{
    name        = appName,
    version     = appVersion,
    environment = env.EnvironmentName,
    hostname    = Environment.MachineName,   // = ID du conteneur Docker
    dbHost      = new NpgsqlConnectionStringBuilder(connectionString).Host,
    serverTime  = DateTime.UtcNow
})).WithTags("System");

// =====================================================================
// 5. CRUD Students
// =====================================================================
var students = app.MapGroup("/api/students").WithTags("Students");

students.MapGet("/", async (AppDbContext db) =>
    await db.Students.AsNoTracking()
        .OrderBy(s => s.LastName).ThenBy(s => s.FirstName)
        .Select(s => new StudentDto(s.Id, s.FirstName, s.LastName, s.Email, s.CreatedAt))
        .ToListAsync());

students.MapGet("/{id:int}", async (int id, AppDbContext db) =>
    await db.Students.FindAsync(id) is Student s ? Results.Ok(StudentDto.From(s)) : Results.NotFound());

students.MapPost("/", async (StudentInput input, AppDbContext db) =>
{
    if (input.Validate() is { } errors) return Results.ValidationProblem(errors);

    var email = input.Email!.Trim().ToLowerInvariant();
    if (await db.Students.AnyAsync(s => s.Email == email))
        return Results.Conflict(new { message = $"L'email {email} est déjà utilisé." });

    var student = new Student { FirstName = input.FirstName!.Trim(), LastName = input.LastName!.Trim(), Email = email };
    db.Students.Add(student);
    await db.SaveChangesAsync();
    return Results.Created($"/api/students/{student.Id}", StudentDto.From(student));
});

students.MapPut("/{id:int}", async (int id, StudentInput input, AppDbContext db) =>
{
    if (input.Validate() is { } errors) return Results.ValidationProblem(errors);
    var student = await db.Students.FindAsync(id);
    if (student is null) return Results.NotFound();

    var email = input.Email!.Trim().ToLowerInvariant();
    if (await db.Students.AnyAsync(s => s.Email == email && s.Id != id))
        return Results.Conflict(new { message = $"L'email {email} est déjà utilisé." });

    student.FirstName = input.FirstName!.Trim();
    student.LastName  = input.LastName!.Trim();
    student.Email     = email;
    await db.SaveChangesAsync();
    return Results.Ok(StudentDto.From(student));
});

students.MapDelete("/{id:int}", async (int id, AppDbContext db) =>
    await db.Students.Where(s => s.Id == id).ExecuteDeleteAsync() > 0 ? Results.NoContent() : Results.NotFound());

// =====================================================================
// 6. Courses
// =====================================================================
var courses = app.MapGroup("/api/courses").WithTags("Courses");

courses.MapGet("/", async (AppDbContext db) =>
    await db.Courses.AsNoTracking()
        .OrderBy(c => c.Code)
        .Select(c => new CourseDto(c.Id, c.Code, c.Title, c.Credits, c.Enrollments.Count))
        .ToListAsync());

courses.MapPost("/", async (CourseInput input, AppDbContext db) =>
{
    if (input.Validate() is { } errors) return Results.ValidationProblem(errors);

    var code = input.Code!.Trim().ToUpperInvariant();
    if (await db.Courses.AnyAsync(c => c.Code == code))
        return Results.Conflict(new { message = $"Le module {code} existe déjà." });

    var course = new Course { Code = code, Title = input.Title!.Trim(), Credits = input.Credits };
    db.Courses.Add(course);
    await db.SaveChangesAsync();
    return Results.Created($"/api/courses/{course.Id}", new CourseDto(course.Id, course.Code, course.Title, course.Credits, 0));
});

courses.MapDelete("/{id:int}", async (int id, AppDbContext db) =>
    await db.Courses.Where(c => c.Id == id).ExecuteDeleteAsync() > 0 ? Results.NoContent() : Results.NotFound());

// =====================================================================
// 7. Enrollments (inscriptions)
// =====================================================================
var enrollments = app.MapGroup("/api/enrollments").WithTags("Enrollments");

enrollments.MapGet("/", async (AppDbContext db) =>
    await db.Enrollments.AsNoTracking()
        .OrderBy(e => e.Student.LastName).ThenBy(e => e.Course.Code)
        .Select(e => new EnrollmentDto(
            e.Id,
            e.StudentId, e.Student.FirstName + " " + e.Student.LastName,
            e.CourseId, e.Course.Code, e.Course.Title,
            e.Grade, e.EnrolledAt))
        .ToListAsync());

enrollments.MapPost("/", async (EnrollmentInput input, AppDbContext db) =>
{
    if (input.Validate() is { } errors) return Results.ValidationProblem(errors);

    if (!await db.Students.AnyAsync(s => s.Id == input.StudentId))
        return Results.NotFound(new { message = "Étudiant introuvable." });
    if (!await db.Courses.AnyAsync(c => c.Id == input.CourseId))
        return Results.NotFound(new { message = "Module introuvable." });
    if (await db.Enrollments.AnyAsync(e => e.StudentId == input.StudentId && e.CourseId == input.CourseId))
        return Results.Conflict(new { message = "Cet étudiant est déjà inscrit à ce module." });

    var enrollment = new Enrollment { StudentId = input.StudentId, CourseId = input.CourseId, Grade = input.Grade };
    db.Enrollments.Add(enrollment);
    await db.SaveChangesAsync();
    return Results.Created($"/api/enrollments/{enrollment.Id}", new { enrollment.Id });
});

enrollments.MapDelete("/{id:int}", async (int id, AppDbContext db) =>
    await db.Enrollments.Where(e => e.Id == id).ExecuteDeleteAsync() > 0 ? Results.NoContent() : Results.NotFound());

app.Run();
