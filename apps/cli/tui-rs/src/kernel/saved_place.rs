use std::collections::HashMap;
use std::io;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::PoisonError;
use std::time::Duration;

const TRANSCRIPT: &str = "transcript.jsonl";
const LOOKS: usize = 5;
pub const LOOK_AGAIN: Duration = Duration::from_millis(25);

#[derive(Debug, Clone)]
pub struct Places {
    project: PathBuf,
    old_projects: PathBuf,
}

impl Places {
    pub fn new(project: PathBuf, state_dir: &Path) -> Self {
        Self {
            project,
            old_projects: state_dir.join("projects"),
        }
    }

    pub fn own(&self, session_id: &str) -> PathBuf {
        self.project.join(session_id)
    }

    pub fn find(&self, session_id: &str) -> Option<PathBuf> {
        let own = self.own(session_id);
        if saved_in(&own) {
            return Some(own);
        }
        let shared = self.project.parent();
        let same_name = self
            .project
            .file_name()
            .map(|name| self.old_projects.join(name).join(session_id));
        let elsewhere = shared
            .and_then(|projects| in_some_project(projects, session_id))
            .or_else(|| same_name.filter(|dir| saved_in(dir)))
            .or_else(|| in_some_project(&self.old_projects, session_id));
        if saved_in(&own) {
            return Some(own);
        }
        elsewhere
    }

    pub fn try_where_saved<T>(
        &self,
        session_id: &str,
        mut attempt: impl FnMut(&Path) -> Attempt<T>,
        mut pause: impl FnMut(),
    ) -> Option<(PathBuf, T)> {
        for look in 0..LOOKS {
            if look > 0 {
                pause();
            }
            let Some(dir) = self.find(session_id) else {
                continue;
            };
            match attempt(&dir) {
                Attempt::Done(answer) => return Some((dir, answer)),
                Attempt::Missing(answer) if saved_in(&dir) => return Some((dir, answer)),
                Attempt::Missing(_) => {}
            }
        }
        None
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Attempt<T> {
    Done(T),
    Missing(T),
}

impl<T> Attempt<io::Result<T>> {
    pub fn of(read: io::Result<T>) -> Self {
        match read {
            Err(why) if why.kind() == io::ErrorKind::NotFound => Self::Missing(Err(why)),
            read => Self::Done(read),
        }
    }
}

#[derive(Debug, Default)]
pub struct LeftBehind(Mutex<HashMap<String, PathBuf>>);

impl LeftBehind {
    pub fn note(&self, places: &Places, session_id: &str, dir: &Path) {
        let mut known = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if dir == places.own(session_id) {
            known.remove(session_id);
        } else {
            known.insert(session_id.to_string(), dir.to_path_buf());
        }
    }

    pub fn dir_while_open(&self, places: &Places, session_id: &str) -> PathBuf {
        let own = places.own(session_id);
        if saved_in(&own) {
            return own;
        }
        let known = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match known.get(session_id) {
            Some(dir) if saved_in(dir) => dir.clone(),
            _ => own,
        }
    }
}

fn saved_in(dir: &Path) -> bool {
    dir.join(TRANSCRIPT).is_file()
}

fn in_some_project(projects: &Path, session_id: &str) -> Option<PathBuf> {
    std::fs::read_dir(projects)
        .ok()?
        .flatten()
        .map(|project| project.path().join(session_id))
        .find(|dir| saved_in(dir))
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0123456789abcdef01234567";

    struct Disk {
        root: tempfile::TempDir,
        places: Places,
    }

    impl Disk {
        fn new() -> Self {
            let root = tempfile::tempdir().expect("root");
            let places = Places::new(
                root.path().join("sessions/projects/now"),
                &root.path().join("state"),
            );
            Self { root, places }
        }

        fn at(&self, project: &str) -> PathBuf {
            self.root.path().join(project).join(ID)
        }

        fn save(&self, project: &str, goal: Option<&str>) -> PathBuf {
            let dir = self.at(project);
            std::fs::create_dir_all(&dir).expect("mkdir");
            std::fs::write(dir.join(TRANSCRIPT), "{}\n").expect("transcript");
            if let Some(goal) = goal {
                std::fs::write(dir.join("goal.json"), goal).expect("goal");
            }
            dir
        }

        fn goal(&self) -> Option<(PathBuf, io::Result<String>)> {
            self.places.try_where_saved(
                ID,
                |dir| Attempt::of(std::fs::read_to_string(dir.join("goal.json"))),
                || {},
            )
        }
    }

    #[test]
    fn the_project_comes_first_then_the_shared_directory_then_the_old_one() {
        let disk = Disk::new();
        assert_eq!(disk.places.find(ID), None);
        std::fs::create_dir_all(disk.at("sessions/projects/empty")).expect("mkdir");
        assert_eq!(disk.places.find(ID), None);
        let old = disk.save("state/projects/before", None);
        assert_eq!(disk.places.find(ID), Some(old));
        let shared = disk.save("sessions/projects/before", None);
        assert_eq!(disk.places.find(ID), Some(shared));
        let own = disk.save("sessions/projects/now", None);
        assert_eq!(disk.places.find(ID), Some(own));
    }

    #[test]
    fn in_the_old_directory_the_project_of_the_same_name_comes_first() {
        let disk = Disk::new();
        for n in 0..20 {
            disk.save(&format!("state/projects/other-{n}"), Some("out of date"));
        }
        let same_name = disk.save("state/projects/now", Some("ship it"));
        let (dir, goal) = disk.goal().expect("found");
        assert_eq!((dir, goal.expect("goal").as_str()), (same_name, "ship it"));
    }

    #[test]
    fn a_session_moved_between_the_search_and_the_read_is_looked_for_again() {
        let disk = Disk::new();
        let before = disk.save("sessions/projects/before", Some("ship it"));
        let now = disk.at("sessions/projects/now");
        let mut looked = Vec::new();
        let found = disk.places.try_where_saved(
            ID,
            |dir| {
                if looked.is_empty() {
                    std::fs::create_dir_all(now.parent().unwrap()).expect("mkdir");
                    std::fs::rename(&before, &now).expect("move");
                }
                looked.push(dir.to_path_buf());
                Attempt::of(std::fs::read_to_string(dir.join("goal.json")))
            },
            || {},
        );
        let (dir, goal) = found.expect("found");
        assert_eq!((&dir, goal.expect("goal").as_str()), (&now, "ship it"));
        assert_eq!(looked, vec![before, now]);
    }

    #[test]
    fn a_session_nobody_can_see_for_a_moment_is_looked_for_again() {
        let disk = Disk::new();
        let mut waited = 0;
        let found = disk.places.try_where_saved(
            ID,
            |dir| Attempt::of(std::fs::read_to_string(dir.join("goal.json"))),
            || {
                waited += 1;
                if waited == 2 {
                    disk.save("sessions/projects/now", Some("ship it"));
                }
            },
        );
        assert_eq!(found.expect("found").1.expect("goal"), "ship it");
        assert_eq!(waited, 2);
        assert!(Disk::new().goal().is_none());
    }

    #[test]
    fn a_goal_cleared_after_the_move_does_not_come_back_from_the_old_copy() {
        let disk = Disk::new();
        disk.save("state/projects/now", Some("old goal"));
        let own = disk.save("sessions/projects/now", None);
        let (dir, goal) = disk.goal().expect("found");
        assert_eq!(dir, own);
        assert_eq!(goal.unwrap_err().kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn what_an_open_session_writes_goes_to_the_directory_it_is_in_now() {
        let disk = Disk::new();
        let left = LeftBehind::default();
        let own = disk.at("sessions/projects/now");
        assert_eq!(left.dir_while_open(&disk.places, ID), own);
        let before = disk.save("sessions/projects/before", None);
        assert_eq!(left.dir_while_open(&disk.places, ID), own);
        left.note(&disk.places, ID, &before);
        assert_eq!(left.dir_while_open(&disk.places, ID), before);
        std::fs::create_dir_all(own.parent().unwrap()).expect("mkdir");
        std::fs::write(&own, "in the way").expect("a file in the way");
        assert_eq!(disk.places.find(ID), Some(before.clone()));
        assert_eq!(left.dir_while_open(&disk.places, ID), before);
        std::fs::remove_file(&own).expect("remove");
        disk.save("sessions/projects/now", None);
        assert_eq!(left.dir_while_open(&disk.places, ID), own);
        left.note(&disk.places, ID, &own);
        std::fs::remove_dir_all(&own).expect("remove");
        assert_eq!(left.dir_while_open(&disk.places, ID), own);
    }
}
