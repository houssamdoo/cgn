using Frontend.Models;
using Frontend.Services;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Frontend.Pages;

public class CoursesModel(ApiClient api) : PageModel
{
    public List<CourseDto> Courses { get; private set; } = [];
    public string? LoadError { get; private set; }

    [BindProperty] public CourseInput Input { get; set; } = new();

    public async Task OnGetAsync()
    {
        try { Courses = await api.GetCoursesAsync(); }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
        { LoadError = $"Impossible de joindre le backend ({ex.Message})"; }
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var r = await api.CreateCourseAsync(Input);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Module ajouté." : r.Error;
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostDeleteAsync(int id)
    {
        var r = await api.DeleteCourseAsync(id);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Module supprimé." : r.Error;
        return RedirectToPage();
    }
}
