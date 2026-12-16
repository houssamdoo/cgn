using System.Net.Http.Json;
using System.Text.Json;
using Frontend.Models;

namespace Frontend.Services;

public record ApiResult(bool Success, string? Error)
{
    public static ApiResult Ok() => new(true, null);
    public static ApiResult Fail(string error) => new(false, error);
}

/// <summary>Client HTTP typé vers le backend (BaseAddress = BACKEND_URL).</summary>
public class ApiClient(HttpClient http)
{
    // ---------- Système ----------
    public Task<AppInfo?> GetInfoAsync() => http.GetFromJsonAsync<AppInfo>("api/info");

    public async Task<bool> IsHealthyAsync()
    {
        try { using var r = await http.GetAsync("health"); return r.IsSuccessStatusCode; }
        catch { return false; }
    }

    // ---------- Students ----------
    public async Task<List<StudentDto>> GetStudentsAsync() =>
        await http.GetFromJsonAsync<List<StudentDto>>("api/students") ?? [];

    public Task<ApiResult> CreateStudentAsync(StudentInput i) => Send(() => http.PostAsJsonAsync("api/students", i));
    public Task<ApiResult> DeleteStudentAsync(int id)        => Send(() => http.DeleteAsync($"api/students/{id}"));

    // ---------- Courses ----------
    public async Task<List<CourseDto>> GetCoursesAsync() =>
        await http.GetFromJsonAsync<List<CourseDto>>("api/courses") ?? [];

    public Task<ApiResult> CreateCourseAsync(CourseInput i) => Send(() => http.PostAsJsonAsync("api/courses", i));
    public Task<ApiResult> DeleteCourseAsync(int id)       => Send(() => http.DeleteAsync($"api/courses/{id}"));

    // ---------- Enrollments ----------
    public async Task<List<EnrollmentDto>> GetEnrollmentsAsync() =>
        await http.GetFromJsonAsync<List<EnrollmentDto>>("api/enrollments") ?? [];

    public Task<ApiResult> CreateEnrollmentAsync(EnrollmentInput i) => Send(() => http.PostAsJsonAsync("api/enrollments", i));
    public Task<ApiResult> DeleteEnrollmentAsync(int id)           => Send(() => http.DeleteAsync($"api/enrollments/{id}"));

    // ---------- Helpers ----------
    private static async Task<ApiResult> Send(Func<Task<HttpResponseMessage>> call)
    {
        try
        {
            using var r = await call();
            if (r.IsSuccessStatusCode) return ApiResult.Ok();
            var body = await r.Content.ReadAsStringAsync();
            return ApiResult.Fail(ExtractMessage(body) ?? $"Erreur HTTP {(int)r.StatusCode}");
        }
        catch (HttpRequestException ex)
        {
            return ApiResult.Fail($"Backend injoignable ({ex.Message})");
        }
    }

    // Lit { "message": ... } ou un ValidationProblem { "errors": { ... } }
    private static string? ExtractMessage(string body)
    {
        if (string.IsNullOrWhiteSpace(body)) return null;
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            if (root.TryGetProperty("errors", out var errs) && errs.ValueKind == JsonValueKind.Object)
                return string.Join(" ", errs.EnumerateObject()
                    .SelectMany(p => p.Value.EnumerateArray().Select(v => v.GetString() ?? "")));
            if (root.TryGetProperty("message", out var m)) return m.GetString();
            if (root.TryGetProperty("title", out var t)) return t.GetString();
        }
        catch (JsonException) { }
        return body;
    }
}
