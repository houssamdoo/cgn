using Frontend.Models;
using Frontend.Services;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Frontend.Pages;

public class StudentsModel(ApiClient api) : PageModel
{
    public List<StudentDto> Students { get; private set; } = [];
    public string? LoadError { get; private set; }

    [BindProperty] public StudentInput Input { get; set; } = new();

    public async Task OnGetAsync()
    {
        try { Students = await api.GetStudentsAsync(); }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
        { LoadError = $"Impossible de joindre le backend ({ex.Message})"; }
    }

    public async Task<IActionResult> OnPostAsync()
    {
        var r = await api.CreateStudentAsync(Input);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Étudiant ajouté." : r.Error;
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostDeleteAsync(int id)
    {
        var r = await api.DeleteStudentAsync(id);
        TempData[r.Success ? "Success" : "Error"] = r.Success ? "Étudiant supprimé." : r.Error;
        return RedirectToPage();
    }
}
