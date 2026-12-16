using Frontend.Models;
using Frontend.Services;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Frontend.Pages;

public class IndexModel(ApiClient api) : PageModel
{
    public bool BackendHealthy { get; private set; }
    public AppInfo? Info { get; private set; }
    public int StudentCount { get; private set; }
    public int CourseCount { get; private set; }
    public int EnrollmentCount { get; private set; }
    public string? LoadError { get; private set; }

    public async Task OnGetAsync()
    {
        BackendHealthy = await api.IsHealthyAsync();
        try
        {
            Info = await api.GetInfoAsync();
            StudentCount = (await api.GetStudentsAsync()).Count;
            CourseCount = (await api.GetCoursesAsync()).Count;
            EnrollmentCount = (await api.GetEnrollmentsAsync()).Count;
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
        {
            LoadError = $"Impossible de joindre le backend ({ex.Message})";
        }
    }
}
