namespace Frontend.Models;

// Copies des contrats de l'API backend

public record AppInfo(string Name, string Version, string Environment, string Hostname, string DbHost, DateTime ServerTime);

public record StudentDto(int Id, string FirstName, string LastName, string Email, DateTime CreatedAt);

public record CourseDto(int Id, string Code, string Title, int Credits, int EnrolledCount);

public record EnrollmentDto(
    int Id,
    int StudentId, string StudentName,
    int CourseId, string CourseCode, string CourseTitle,
    decimal? Grade, DateTime EnrolledAt);

// Formulaires (classes mutables pour le model binding Razor Pages)

public class StudentInput
{
    public string FirstName { get; set; } = "";
    public string LastName { get; set; } = "";
    public string Email { get; set; } = "";
}

public class CourseInput
{
    public string Code { get; set; } = "";
    public string Title { get; set; } = "";
    public int Credits { get; set; } = 3;
}

public class EnrollmentInput
{
    public int StudentId { get; set; }
    public int CourseId { get; set; }
    public decimal? Grade { get; set; }
}
