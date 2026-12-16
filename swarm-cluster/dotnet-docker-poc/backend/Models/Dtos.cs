namespace Backend.Models;

// ---- DTO de sortie (ce que l'API renvoie) ----

public record StudentDto(int Id, string FirstName, string LastName, string Email, DateTime CreatedAt)
{
    public static StudentDto From(Student s) => new(s.Id, s.FirstName, s.LastName, s.Email, s.CreatedAt);
}

public record CourseDto(int Id, string Code, string Title, int Credits, int EnrolledCount);

public record EnrollmentDto(
    int Id,
    int StudentId, string StudentName,
    int CourseId, string CourseCode, string CourseTitle,
    decimal? Grade, DateTime EnrolledAt);

// ---- DTO d'entrée (ce que l'API reçoit) + validation simple ----

public record StudentInput(string? FirstName, string? LastName, string? Email)
{
    public Dictionary<string, string[]>? Validate()
    {
        var e = new Dictionary<string, string[]>();
        if (string.IsNullOrWhiteSpace(FirstName)) e["firstName"] = ["Le prénom est obligatoire."];
        if (string.IsNullOrWhiteSpace(LastName))  e["lastName"]  = ["Le nom est obligatoire."];
        if (string.IsNullOrWhiteSpace(Email) || !Email.Contains('@'))
            e["email"] = ["Email invalide."];
        return e.Count == 0 ? null : e;
    }
}

public record CourseInput(string? Code, string? Title, int Credits)
{
    public Dictionary<string, string[]>? Validate()
    {
        var e = new Dictionary<string, string[]>();
        if (string.IsNullOrWhiteSpace(Code) || Code.Length > 20) e["code"] = ["Code obligatoire (20 caractères max)."];
        if (string.IsNullOrWhiteSpace(Title)) e["title"] = ["Le titre est obligatoire."];
        if (Credits is < 1 or > 10) e["credits"] = ["Les crédits doivent être entre 1 et 10."];
        return e.Count == 0 ? null : e;
    }
}

public record EnrollmentInput(int StudentId, int CourseId, decimal? Grade)
{
    public Dictionary<string, string[]>? Validate()
    {
        var e = new Dictionary<string, string[]>();
        if (StudentId <= 0) e["studentId"] = ["Étudiant obligatoire."];
        if (CourseId <= 0)  e["courseId"]  = ["Module obligatoire."];
        if (Grade is < 0 or > 20) e["grade"] = ["La note doit être entre 0 et 20."];
        return e.Count == 0 ? null : e;
    }
}
