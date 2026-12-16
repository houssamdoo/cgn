using Backend.Models;
using Microsoft.EntityFrameworkCore;

namespace Backend.Data;

public class AppDbContext(DbContextOptions<AppDbContext> options) : DbContext(options)
{
    public DbSet<Student> Students => Set<Student>();
    public DbSet<Course> Courses => Set<Course>();
    public DbSet<Enrollment> Enrollments => Set<Enrollment>();

    // Le schéma est créé par database/init.sql : ici on ne fait que le MAPPING
    // classes C# (PascalCase)  <->  tables/colonnes PostgreSQL (snake_case)
    protected override void OnModelCreating(ModelBuilder mb)
    {
        mb.Entity<Student>(e =>
        {
            e.ToTable("students");
            e.HasKey(x => x.Id);
            e.Property(x => x.Id).HasColumnName("id");
            e.Property(x => x.FirstName).HasColumnName("first_name").HasMaxLength(100);
            e.Property(x => x.LastName).HasColumnName("last_name").HasMaxLength(100);
            e.Property(x => x.Email).HasColumnName("email").HasMaxLength(255);
            e.Property(x => x.CreatedAt).HasColumnName("created_at").HasDefaultValueSql("now()");
            e.HasIndex(x => x.Email).IsUnique();
        });

        mb.Entity<Course>(e =>
        {
            e.ToTable("courses");
            e.HasKey(x => x.Id);
            e.Property(x => x.Id).HasColumnName("id");
            e.Property(x => x.Code).HasColumnName("code").HasMaxLength(20);
            e.Property(x => x.Title).HasColumnName("title").HasMaxLength(200);
            e.Property(x => x.Credits).HasColumnName("credits");
            e.Property(x => x.CreatedAt).HasColumnName("created_at").HasDefaultValueSql("now()");
            e.HasIndex(x => x.Code).IsUnique();
        });

        mb.Entity<Enrollment>(e =>
        {
            e.ToTable("enrollments");
            e.HasKey(x => x.Id);
            e.Property(x => x.Id).HasColumnName("id");
            e.Property(x => x.StudentId).HasColumnName("student_id");
            e.Property(x => x.CourseId).HasColumnName("course_id");
            e.Property(x => x.Grade).HasColumnName("grade").HasPrecision(4, 2);
            e.Property(x => x.EnrolledAt).HasColumnName("enrolled_at").HasDefaultValueSql("now()");

            e.HasOne(x => x.Student).WithMany(s => s.Enrollments)
             .HasForeignKey(x => x.StudentId).OnDelete(DeleteBehavior.Cascade);
            e.HasOne(x => x.Course).WithMany(c => c.Enrollments)
             .HasForeignKey(x => x.CourseId).OnDelete(DeleteBehavior.Cascade);

            e.HasIndex(x => new { x.StudentId, x.CourseId }).IsUnique();
        });
    }
}
