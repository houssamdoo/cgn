using Frontend.Models;
using Frontend.Services;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;
using Microsoft.AspNetCore.Mvc.Rendering;

namespace Frontend.Pages;

public class EnrollmentsModel(ApiClient api) : PageModel
{
    public List<EnrollmentDto> Enrollments { get; private set; } = [];
    public List<SelectListItem> StudentOptions { get; private set; } = [];
    public List<SelectListItem> CourseOptions { get; private set; } = [];
    public string? LoadError { get; private set; }

    [BindProperty] public EnrollmentInput Input { get; set; } = new();

    public async Task OnGetAsync()
    {
        try
        {
            Enrollments = await api.GetEnrollmentsAsync();
            StudentOptions = (await api.GetStudentsAsync())
                .Select(s => new SelectListItem($"{s.FirstName} {s.LastName}", s.Id.ToString())).ToList();
            CourseOptions = (await api.GetCoursesAsync())
                .Select(c => new SelectListItem($"{c.Code} - {c.Title}", c.Id.ToString())).ToList();
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
        {
            LoadError = $"Impossible de joindre le backend ({ex.Message})";
        }
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var r = await api.CreateEnrollmentAsync(Input);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Inscription enregistrée." : r.Error;
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostDeleteAsync(int id)
    {
        var r = await api.DeleteEnrollmentAsync(id);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Inscription supprimée." : r.Error;
        return RedirectToPage();
    }
}
